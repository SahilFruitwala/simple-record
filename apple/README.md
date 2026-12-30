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
scripts/selftest.sh      # records, edits and exports made-up media, checks the sync (needs ffmpeg)
scripts/bundle.sh        # release build -> dist/SimpleRecord.app (bundle ID com.heyfabrika.rec.native)
open dist/SimpleRecord.app
```

Set `REC_SIGN_IDENTITY` to your Apple Development identity so the Screen Recording grant
survives rebuilds. `open Package.swift` opens it in Xcode.

## How it works

Like [Screen Charm](https://screencharm.com), it records raw and edits after: a recording is a
`.simplerecord` package (screen at native resolution with system audio and the mic, the camera,
the pointer's positions, clicks and images, and `project.json`). Everything else is applied in
the editor and stays editable and undoable:

- **Auto-zoom** on every click, found when the recording stops. On the timeline you can move
  and resize each zoom, set its level, make it follow the pointer, remove it, or find them again.
- **Pointer** drawn again from the recording: smoothed by a spring, any size, click ripples,
  fades out when idle, and pressed state.
- **Motion blur** on everything that moves (zooms, pans, the pointer, layout changes),
  integrated over the shutter in the compositor's shader.
- **Style**: nine layouts, five frame shapes, the camera bubble (shape, size, roundness, border,
  shadow, mirror), background presets, padding, corner radius and shadow.
- **Cuts and speed**: split at the playhead (⌘B), delete clips, 0.5-16x per clip with the
  pitch kept.
- **Export** through the same compositor the editor plays (HEVC, H.264 or ProRes, up to 5K).

The recording window shows the same scene live, with layouts gliding on springs; drag the
camera bubble and it springs into the nearest corner.

See [PLAN.md](PLAN.md) for the architecture and the next phases.

## Layout

| Module | What |
|---|---|
| `SimpleRecordKit` | Pure Swift, unit-tested: layouts, springs, sampled motion tracks, smart zoom, the `Look`, `EditProject` and `FrameDescriber`. |
| `SimpleRecordEngine` | Capture, raw recording, the Metal compositor, and `ProjectComposition` (AVComposition + a custom video compositor shared by playback and export). |
| `SimpleRecord` | The SwiftUI app: recording window, editor, settings, menu bar. |
