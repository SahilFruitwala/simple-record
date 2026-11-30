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

## Architecture

```
apple/
  Package.swift
  Sources/
    SimpleRecordKit/     pure Swift (Foundation only): layouts, springs, smart zoom,
                         settings. Unit-tested, also builds on Linux.
    SimpleRecordEngine/  capture, Metal compositor, writer, recorder, exporter
    SimpleRecord/        the SwiftUI app
  Tests/SimpleRecordKitTests/
  scripts/bundle.sh      builds SimpleRecord.app from the package
```

### Frame path (recording)

```
SCStream (screen, IOSurface BGRA) ─┐
AVCaptureSession (camera, 420v) ──┼─> CVMetalTextureCache ─> Compositor (Metal)
                                  │        layers + springs + motion blur
                                  │                │
                                  │   IOSurface pixel buffer from a pool
                                  │        ├─> AVAssetWriter (HEVC/H.264/ProRes, hardware)
                                  │        └─> preview CAMetalLayer (display-paced)
SCStream audio + mic ─────────────┴─> AVAssetWriter audio inputs (AAC)
```

Smart zoom recordings also keep the screen and camera on their own, and log the cursor,
clicks and keys per frame. The editor then shows the zooms on a timeline, previews them
live through the same compositor and exports the zoomed movie offline (faster than real
time) with the same motion blur.

### Compositor

One render pass per frame. For each layer, a vertex shader places a quad; the fragment
shader:

- evaluates the shape's signed distance (rounded rect, circle, pill, squircle as a
  superellipse) for anti-aliased edges, border and a soft drop shadow drawn in a pass
  underneath;
- samples the source through the layer's content transform (fit, mirror, and the zoom
  view for the screen), with bilinear filtering and a mip chain for downscaling;
- **motion blur**: each layer carries its transform at the start and end of the
  shutter. The pixel's source coordinate is computed for both, and N taps along that
  segment are averaged (N from the distance in output pixels, 1 to 24). This covers zoom,
  pan, moves and resizes, since they're all affine.

Background: gradient or image, rendered once per size into a cached texture.

### Motion

`Spring` is a damped harmonic oscillator integrated analytically (exact for any
time step, so it doesn't depend on the frame rate), parameterised like SwiftUI's
`spring(response:dampingFraction:)`. `SpringRect`, `SpringView` (zoom width + center,
one spring so the view's edges move together) and `SpringValue` build on it. The
compositor asks each layer for its value at the shutter's open and close times.

## Phases

| Phase | Scope | Status |
|---|---|---|
| 1 | Package, CI on macOS. Kit: layouts (9 templates, 5 frame shapes), springs, smart zoom (port of `zoom.rs`), settings. Engine: Metal compositor with shapes, shadows, borders, motion blur; screen + system audio + mic capture; camera; writer; recorder with smart-zoom sidecars; exporter. App: main window with live preview, scene gallery, camera bubble drag with spring snap, background presets, record/pause/stop, menu bar extra, settings. | In progress |
| 2 | Smart zoom editor: timeline with zoom segments (drag, resize, level), scrubbing preview, export with progress. Smooth cursor (hide the captured cursor and draw a sprung one, with click ripples). | |
| 3 | Custom scenes (layers: image, text, color, video, other displays/cameras), studio mode, announcements, chroma key and color correction in the shader, region and window capture, per-app audio. | |
| 4 | Audio: mic filters (high-pass, RNNoise via a small C library or Apple's voice processing, gate, compressor) in an AVAudioEngine graph, monitoring, meters. | |
| 5 | Live: replay buffer (VTCompressionSession ring), RTMP/RTMPS over Network.framework, SRT, WHIP. Stream keys in Keychain. | |
| 6 | Parity check against the Rust app, then remove the Rust app, `zerorec/` and `vendor/`, move CI and release to the Swift build. | |

Until phase 6 both apps live in the repository; the Rust app keeps building and
releasing as it does now.
