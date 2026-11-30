# SimpleRecord (native)

The Swift rewrite of SimpleRecord: SwiftUI and AppKit for the interface, and a Metal
compositor with real motion blur, all on Apple frameworks with no FFI. See
[PLAN.md](PLAN.md) for why, how it's built and the phases. The Rust app in the repository
root keeps working and shipping until the native app reaches parity.

## Build and run

Needs macOS 15 and Xcode 16 or later.

```sh
cd apple
swift build              # debug build
swift test               # layouts, springs, smart zoom
scripts/bundle.sh        # release build -> dist/SimpleRecord.app (bundle ID com.heyfabrika.rec.native)
open dist/SimpleRecord.app
```

Set `REC_SIGN_IDENTITY` to your Apple Development identity so the Screen Recording grant
survives rebuilds. `open Package.swift` opens it in Xcode.

## What's in phase 1

- **Main window**: a live preview of exactly what's recorded, drawn by the same Metal
  compositor as the file, at the display's refresh rate; the scene gallery (miniatures drawn
  from the real layouts); frame shape; camera bubble (shape, size, roundness, border, shadow,
  mirror, drag it anywhere and it springs into a corner); background presets and spacing;
  smart zoom and motion blur settings; camera, mic and system audio toggles; an animated
  record button, pause and timer.
- **Recording**: the display at native resolution through ScreenCaptureKit (with system
  audio and the mic), the camera through AVCaptureSession, composed on the GPU and encoded by
  the hardware (HEVC, H.264 or ProRes) through AVAssetWriter. Scene changes glide on springs
  while recording.
- **Smart zoom**: the screen and camera are also kept on their own with a cursor and click
  log; afterwards the zooms appear on a timeline (drag to move, right-click to remove, change
  the level, find again) and **Export Zoomed Video** renders them with the zoom spring and
  motion blur, faster than real time.
- **Menu bar extra** and **Settings** (display, resolution, frame rate, codec, bitrate, file
  type, cursor, folder, microphone).

## Layout

| Module | What |
|---|---|
| `SimpleRecordKit` | Pure Swift: layouts (`Layout.swift`), analytic springs (`Spring.swift`), smart zoom (`SmartZoom.swift`), settings, project files. Unit-tested. |
| `SimpleRecordEngine` | `ScreenCapture`, `CameraCapture`, `InputTracker`, `Compositor` + `Shaders` (Metal), `SceneAnimator`, `MovieWriter`, `RecordingEngine`, `ZoomExporter`. |
| `SimpleRecord` | The SwiftUI app. |
