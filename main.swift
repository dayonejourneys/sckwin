// sckwin: capture ONE app's window with ScreenCaptureKit and write raw
// NV12 frames to stdout, for the eyepiece.py --x264 path.
// DayLink (Dec 8, 2026): a fork of suhocki's sckcap (MIT) with the
// window selection from his sckenc grafted in. sckcap captures a
// display only, so DayLink's window mode was a crop of the display
// frame — a rectangle of the desktop, not the window itself. This
// tool instead gives SCStream a desktop-independent window filter:
// the stream carries the window's own content (occlusion by other
// windows does not intrude), follows the window when it moves or
// resizes, and is scaled to WxH with the aspect ratio preserved
// (letterboxed on black). With no app argument it behaves exactly
// like sckcap (whole display), so the sender can fall back safely.
// Usage: sckwin [width] [height] [fps] [displayIndex] [appNameSubstring]
import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import VideoToolbox

let args = CommandLine.arguments
let W = args.count > 1 ? Int(args[1])! : 1920
let H = args.count > 2 ? Int(args[2])! : 1080
let FPS = args.count > 3 ? Int(args[3])! : 60
let displayIndex = args.count > 4 ? Int(args[4])! : 0
let APP = args.count > 5 ? args[5].lowercased() : ""

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)
let out = FileHandle.standardOutput
let frameBytes = W * H * 3 / 2
// The idle filler repeats lastFrame whenever the captured window
// pauses. It must be a valid black frame: an all-zero NV12 buffer
// is not black — its zeroed chroma renders bright green on the
// goggles (field, Dec 8, 2026: switching to an app whose window
// was not yet active showed green until the window activated and
// real frames arrived). Limited-range black is Y=16, U=V=128.
// The filler stays SILENT until the first real frame has been
// written (Dec 8, 2026): a found-but-minimized window starts the
// stream but produces no frames, and repeating the black seed
// would hand the stream over to black instantly, hiding the
// sender's switching card. Silence lets the card show at the
// gate; the repeat-last-frame filler still covers mid-stream
// pauses once real frames exist.
var lastFrame = Data(count: frameBytes)
var hasRealFrame = false
lastFrame.withUnsafeMutableBytes { dst in
    let base = dst.baseAddress!
    memset(base, 16, W * H)
    memset(base + W * H, 128, W * H / 2)
}
var lastWrite = DispatchTime.now()
let lock = NSLock()
var newFrames = 0, repeats = 0

func log(_ s: String) {
    FileHandle.standardError.write("sckwin: \(s)\n".data(using: .utf8)!)
}

func write(_ d: Data) {
    do { try out.write(contentsOf: d) } catch { exit(0) }  // reader gone
    lastWrite = DispatchTime.now()
}

final class Output: NSObject, SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        // skip idle/blank status frames
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = att.first?[.status] as? Int, let st = SCFrameStatus(rawValue: raw), st != .complete { return }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        var d = Data(count: frameBytes)
        d.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
            var off = 0
            for plane in 0..<2 {
                let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
                let bpr = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                let rows = plane == 0 ? H : H / 2
                for r in 0..<rows {
                    memcpy(dst.baseAddress! + off, base + r * bpr, W)
                    off += W
                }
            }
        }
        lock.lock(); lastFrame = d; hasRealFrame = true; newFrames += 1; write(d); lock.unlock()
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("stream stopped: \(error)")
        exit(1)
    }
}

let output = Output()
var stream: SCStream?

// Process initialization (Dec 8, 2026): before capture starts,
// build a VideoToolbox session on the main thread the way sckenc
// does (its makeSession call: a real output callback, the
// hardware-encoder specification, properties set, and
// PrepareToEncodeFrames), and keep it alive for the process
// lifetime. A/B evidence: sckenc captures a window standalone;
// this tool without an equivalent step aborts in CGS_REQUIRE_INIT
// (CGInitialization.c) when the window-filter stream starts —
// the process's window-server connection was never initialized.
// A first, shallow replica (nil callback, no specification, no
// Prepare, immediate invalidate) did NOT cure it, so this build
// replicates makeSession faithfully and logs its status, and
// SCKWIN_DIAG=1 adds a breadcrumb before every startup step so
// the exact aborting call names itself. ffmpeg does the actual
// encoding; this session performs initialization only.
let initCallback: VTCompressionOutputCallback = { _, _, _, _, _ in }
var keepAliveSession: VTCompressionSession?
let initStatus = VTCompressionSessionCreate(
    allocator: nil, width: Int32(W), height: Int32(H),
    codecType: kCMVideoCodecType_H264,
    encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
    imageBufferAttributes: nil, compressedDataAllocator: nil,
    outputCallback: initCallback, refcon: nil,
    compressionSessionOut: &keepAliveSession)
if initStatus == noErr, let s = keepAliveSession {
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
    VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
    VTCompressionSessionPrepareToEncodeFrames(s)
    log("init: video session prepared (status \(initStatus))")
} else {
    log("init: video session create failed (status \(initStatus))")
}

let DIAG = ProcessInfo.processInfo.environment["SCKWIN_DIAG"] != nil
func step(_ s: String) { if DIAG { log("step: \(s)") } }

Task {
    do {
        let cfg = SCStreamConfiguration()
        cfg.width = W
        cfg.height = H
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(FPS))
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        cfg.showsCursor = true
        cfg.queueDepth = 3
        cfg.scalesToFit = true
        cfg.preservesAspectRatio = true
        cfg.backgroundColor = .black
        // The display filter is created FIRST and unconditionally,
        // exactly as in sckenc and sckcap, even when a window
        // filter replaces it below. This line is load-bearing:
        // creating a window filter in a process that has not yet
        // created a display filter aborts in CGS_REQUIRE_INIT
        // (CGInitialization.c) — the display filter is what
        // initializes this process's window-server connection.
        // Localized by SCKWIN_DIAG breadcrumbs on Dec 8, 2026:
        // both content fetches and the window search completed;
        // the abort was at SCContentFilter(desktopIndependentWindow:).
        // Do not restructure this away.
        step("content fetch (on-screen)")
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        step("content fetch done")
        guard displayIndex < content.displays.count else { log("no display \(displayIndex)"); exit(1) }
        let display = content.displays[displayIndex]
        var filter = SCContentFilter(display: display, excludingWindows: [])
        step("display filter created")
        var what = "display \(display.displayID) \(display.width)x\(display.height)"
        if !APP.isEmpty {
            // The window search is sckenc's: match by app name, bundle id
            // or window title (substring, case-insensitive), windows over
            // 300x200 only, largest wins. All windows are searched, not
            // just on-screen ones — a fullscreen game lives in its own
            // Space. The app has already confirmed the window exists, so
            // the wait here is short; if it never appears, exit loudly
            // rather than streaming the wrong thing.
            func match(_ w: SCWindow) -> Bool {
                let keys = [w.owningApplication?.applicationName, w.owningApplication?.bundleIdentifier, w.title]
                return w.frame.width > 300 && w.frame.height > 200 && keys.contains { ($0 ?? "").lowercased().contains(APP) }
            }
            var found: SCWindow?
            for i in 0..<15 {
                step("window search fetch")
                let all = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
                found = all.windows.filter(match).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height })
                if found != nil { break }
                if i == 0 {
                    let apps = Set(all.windows.filter { $0.frame.width > 300 }.compactMap { $0.owningApplication?.applicationName }).sorted()
                    log("no window for '\(APP)' yet, waiting. Apps with windows: \(apps.joined(separator: ", "))")
                }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let w = found else { log("no window for '\(APP)'"); exit(1) }
            step("window found")
            filter = SCContentFilter(desktopIndependentWindow: w)
            step("window filter created")
            what = "window '\(w.title ?? "")' of \(w.owningApplication?.applicationName ?? "") \(Int(w.frame.width))x\(Int(w.frame.height))"
        }
        step("stream creation")
        let s = SCStream(filter: filter, configuration: cfg, delegate: output)
        step("stream created; adding output")
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cap", qos: .userInteractive))
        step("starting capture")
        try await s.startCapture()
        step("capture started")
        stream = s
        log("capturing \(what) -> \(W)x\(H)@\(FPS)")
        if !APP.isEmpty {
            // A found window that produces nothing is almost always
            // minimized or hidden (Dec 8, 2026): say so once, so the
            // app can raise its bring-the-window-forward notice for
            // this case too (the "no window for" lines only cover
            // windows that were never found).
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                lock.lock(); let produced = newFrames; lock.unlock()
                if produced == 0 { log("no frames from the window yet — minimized or hidden windows send none") }
            }
        }
    } catch {
        log("\(error)")
        exit(1)
    }
}

// idle filler: repeat the last frame when nothing new arrived for one frame interval
let interval = 1.0 / Double(FPS)
Thread {
    // precise filler loop (GCD timers coalesce and fired too rarely at 100 fps)
    while true {
        usleep(1000)
        lock.lock()
        let since = Double(DispatchTime.now().uptimeNanoseconds - lastWrite.uptimeNanoseconds) / 1e9
        if stream != nil && hasRealFrame && since >= interval { repeats += 1; write(lastFrame) }
        lock.unlock()
    }
}.start()
if ProcessInfo.processInfo.environment["SCKWIN_STATS"] != nil {
    Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
        lock.lock(); FileHandle.standardError.write("sckwin: new \(newFrames/2)/s repeat \(repeats/2)/s\n".data(using: .utf8)!)
        newFrames = 0; repeats = 0; lock.unlock()
    }
}
RunLoop.main.run()
