# sckwin

Capture one app's window on macOS with ScreenCaptureKit and write raw NV12 frames to stdout.

Most capture tools film the whole screen and cut out a rectangle. sckwin points the capture straight at the one window instead, using the desktop independent window filter ScreenCaptureKit provides for exactly that. The stream carries the window's own content, so other windows sitting on top of it never get in the way, and it follows the window when it moves or changes size. Frames are scaled to the requested size with the aspect ratio kept, letterboxed on black, ready to pipe into an encoder such as ffmpeg.

With no app argument it behaves like a plain display capture, so a caller can fall back safely.

## Usage

```
sckwin [width] [height] [fps] [displayIndex] [appNameSubstring]
```

Defaults are 1920, 1080, 60, display 0, and no app (whole display). The app name is matched as a substring against the running apps. Example, capture the Simulator window and encode it:

```
sckwin 1920 1080 60 0 Simulator | ffmpeg -f rawvideo -pix_fmt nv12 -s 1920x1080 -r 60 -i - ...
```

## Notes

**Minimized windows:** a minimized window sends no frames, so the picture in the goggles goes black while it is minimized. DayLink covers that black with a splash screen reminding the user to select the window. Restore the window and the picture comes back on its own.

## Build

One file, no dependencies beyond the macOS SDK:

```
swiftc -O -target arm64-apple-macosx14.0 -o sckwin main.swift
```

Requires macOS 14 or later and Screen Recording permission for the process that runs it.

## Origin and credit

sckwin is a fork of sckcap from suhocki's dji-goggles3-pc-display project, with the window selection from his sckenc grafted in. It was written for DayLink, which streams a Mac screen or a single app window to DJI Goggles 3. The window filter approach and the capture groundwork are suhocki's; the packaging of the two into one small tool is the DayLink contribution.

## License

Dual licensed. The original code from suhocki's sckcap and sckenc remains under the MIT License, copyright suhocki — see LICENSE. Modifications and additions by Brock Brown are under the GNU Affero General Public License 3.0 — see LICENSE-AGPL.md: free to use, study, modify, and share, including commercially, as long as derivatives stay open under the same license.

Versions of this repository published before December 10, 2026 were offered under the MIT License in full, and copies obtained under those terms keep them. Copies published on December 10, 2026 carried the PolyForm Noncommercial License 1.0.0 for Brock Brown's parts, and copies obtained under those terms keep them too.
