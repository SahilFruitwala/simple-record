# SimpleRecord native: the plan

SimpleRecord moves from Rust (egui on wgpu, with the zerorec engine calling Apple
frameworks through objc2) to a native Swift app: SwiftUI and AppKit for the interface,
and the same Apple frameworks, called directly, for the engine.

## Why

The engine already runs entirely on Apple frameworks (ScreenCaptureKit, AVFoundation,
VideoToolbox, CoreImage, Metal). Rust only wraps them in `objc2` and `unsafe` glue, and
the UI is drawn by egui, which:

- re-lays out and redraws everything each frame, with no Core Animation, no spring
  physics, no system materials (vibrancy, blur), no native controls, menus, sheets or
  accessibility, and no ProMotion-paced animation;
- uploads the preview through wgpu instead of handing an IOSurface to a `CAMetalLayer`.

The compositor goes through CoreImage, whose filter graph can't do per-pixel motion blur
or analytic shapes cheaply. A hand-written Metal shader can draw every layer (rounded
rects, squircles, shadows, borders, chroma key) in one pass and blur along each pixel's
real motion.

So in Swift we get native motion and materials, one language for UI and engine, no FFI,
and a faster compositor.

## Goals

1. **Motion**: every movement (zoom, pan, layer moves, scene changes, the camera bubble,
   UI) runs on a spring, not a fixed-duration ease. Springs keep velocity when retargeted,
   so a zoom that changes focus mid-flight never jerks.
2. **Motion blur**: the compositor blurs each pixel along its own motion during the
   frame's shutter (180° by default), with taps adapted to the distance moved. A still
   picture takes one tap and costs nothing extra.
3. **Performance**: zero-copy all the way. ScreenCaptureKit's IOSurfaces become Metal
   textures through `CVMetalTextureCache`; the compositor renders into IOSurface-backed
   pixel buffers from a `CVPixelBufferPool`, which AVAssetWriter's hardware encoder
   takes as they are. The preview shows the same texture in a `CAMetalLayer`, paced by
   the display (120 Hz on ProMotion). No CPU copies of frames.
4. **Native look**: SwiftUI with the system's materials, SF Symbols, `MenuBarExtra`,
   `Settings` scene, real keyboard shortcuts, accessibility for free.

## Reference

[Screen Charm](https://screencharm.com) sets the bar for the feel: record raw, then everything
is applied after recording and stays editable — auto-zoom on every click (level, duration,
follow the pointer, per zoom), a re-rendered smooth pointer (size, smoothing, click ripples,
hidden when idle), automatic motion blur on pointer moves and zooms, video style (padding,
corner radius, shadow, background), camera layouts (bubble or pinned to an edge, split,
vertical), trim and cut, speed per clip (0.5-16x), blur regions, undo, save and resume,
export up to 4K, previews as smooth as the export on 120 Hz displays.

## Architecture

Recording and editing are separate: the recorder writes raw tracks, and an edit is a pure
description applied when a frame is drawn. One path draws every frame (preview, scrubbing,
export), so what you see is what you export.

```
apple/
  Sources/
    SimpleRecordKit/     pure Swift, unit-tested, no I/O
      Geometry, Layout     rectangles, colours, the 9 layouts and 5 frame shapes
      Spring               closed-form damped springs (frame-rate independent)
      Tracks               SampledTrack (precomputed motion), CursorTrack (smoothing,
                           presence, ripples)
      SmartZoom            zooms from clicks (port of zoom.rs), the zoom track
      Settings             Look (shared by recorder and project), CursorStyle, RecorderSettings
      EditProject          the edit: look, zooms, clips with speed; time mapping; files
      FrameDescriber       (project, motion, time) -> RenderSnapshot; CursorOverlay
      SceneAnimator        live layout changes on springs -> RenderSnapshot
    SimpleRecordEngine/  I/O and GPU
      ScreenCapture, CameraCapture, CursorRecorder   sources
      RawRecorder, MovieWriter                       raw tracks into a project package
      LiveSession          sources + live preview + recording
      Textures             TextureProvider (where layer pictures come from)
      Compositor, Shaders  RenderSnapshot -> pixels (Metal, motion blur)
      ProjectComposition   AVComposition (cuts, speed, sound) + custom AVVideoCompositing
                           that draws each frame with the Compositor; ProjectExporter
    SimpleRecord/        SwiftUI: recording window, editor window, settings, menu bar
```

Design rules: the Kit decides *what* a frame shows and is pure (testable, deterministic);
the engine decides *how* to get pixels and has no layout logic; views bind to a `Look` or
an `EditProject` and never compute geometry themselves. One `RenderSnapshot` type is the
only interface between timelines and the GPU; one `LookInspector` edits a look wherever
it is shown.

### Recording

```
SCStream (screen, native res, no pointer) --> screen.mov  (HEVC, VFR) + system audio + mic
AVCaptureSession (camera)                 --> camera.mov
NSEvent / NSCursor (pointer, clicks, keys) --> events.json + cursors/*.png
                                           --> project.json (look, zooms found from clicks)
```

Nothing is composed while recording, so it costs little more than the encoders. The live
preview draws the same scene as the edit will (layouts glide on springs, the pointer is
redrawn smoothed) at the display's refresh rate.

### Editing and export

`ProjectComposition` builds an `AVMutableComposition` from the clips (cuts and speed
changes apply to video and sound together, pitch kept) and an `AVVideoComposition` whose
custom compositor asks `FrameDescriber` for the frame at that time and draws it with the
`Compositor`. AVPlayer plays it at 120 fps in the editor; `AVAssetExportSession` exports
it. Zoom and pointer motion are precomputed per edit (`ProjectMotion`), so scrubbing to
any time gives exactly the exported frame.

### Compositor

One render pass per frame. Each layer is a quad; the fragment shader integrates it over
the shutter: at each tap the layer's rectangle and the part of its source it shows are
interpolated between shutter open and close, the pixel is shaped by a signed distance
(rounded rect, circle, pill, squircle), bordered and sampled (supersampled when the
source is scaled down, so a 5K screen stays crisp at 1080p). Averaging the taps is real
motion blur for zoom, pan, moves, resizes and the pointer. Taps scale with the distance
moved (1 to 24); a still layer takes one.

## Phases

| Phase | Scope | Status |
|---|---|---|
| 1 | Kit, engine, recording window, editor with timeline (clips, split, speed, zooms: move, resize, level, follow pointer), pointer re-rendering with smoothing and ripples, motion blur, style, undo, export. CI builds and tests on macOS. | Done (builds and tests in CI; not yet used on a Mac) |
| 2 | Vertical split whose screen crop follows the pointer, background images and blur, trim handles on clips, editor shortcuts (Delete, arrows, Space, ⌘B), recent projects, no concurrency warnings. | Done (same) |
| 2c | Live layout changes while recording: each switch is saved with its time (`EditProject.sceneChanges`) and glides over 0.5 s in the editor and export. | Done (unit-tested; not yet used on a Mac) |
| 2b | Camera pinned to the top or bottom edge on landscape frames, device frames (window, browser, laptop, drawn from shapes). | Done |
| 3 | Blur regions, captions (Speech framework, on device; .srt export), mic enhancement (voice isolation, noise gate), mic monitoring, background music (loop, fade), webcam background removal (Vision person segmentation). | Done (unit-tested; not yet used on a Mac) |
| 4 | Overlay layers: text, picture, colour, looping video, other cameras and displays, web pages (live and recorded) (done: Look › Layers). Studio mode: edit Next, then Go Live (done). Announcements: lower third and full screen, text, picture or countdown, live and kept in the recording (done). Region capture (done: File › Record Area…, ⇧⌘A; Settings › Area) and window capture (done), multiple cameras, custom scenes with image/text layers, announcements. | |
| 5 | Live: replay buffer (done: shared H.264 encode of the composed output, save last 15 s–5 min, ⇧⌘S), RTMP and RTMPS streaming (done, key in the keychain; checked against an ffmpeg RTMP server), SRT with MPEG-TS and AES (done, checked against ffmpeg libsrt, plain and encrypted). Not ported: WHIP (needs a WebRTC stack)./SRT/WHIP streaming (port of `zerorec/src/live`). | |
| 6 | Parity check against the Rust app (see PARITY.md), then remove it, `zerorec/` and `vendor/`, and move release to the Swift build. | |

Until phase 6 both apps live in the repository; the Rust app keeps building and
releasing as it does now.
