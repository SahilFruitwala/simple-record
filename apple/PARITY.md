# Parity: Swift app vs Rust app

Phase 6 deletes the Rust app (`src/`, `zerorec/`, `vendor/`) and moves releases to the
Swift build. This compares the two feature by feature, from the Rust settings and
modules, so it's clear what removal would lose. "Checked in code" means it is
implemented and unit- or probe-tested; nothing here replaces trying both apps on a Mac.

## Same or better in Swift

| Area | Rust | Swift |
|---|---|---|
| Screen capture | Display, window, region | Display, window, region (drag picker) |
| Camera | Device, resolution, mirror, shapes, border, shadow | Same; plus edge pinning and drag to snap |
| Layouts | 9 templates, canvas presets | Same templates and canvases; glide on every switch, live and in the editor |
| Switching while recording | Kept | Kept, saved as timed switches and replayed in the edit |
| Custom scenes | Image, text, colour, video, web, other displays and cameras | Overlay layers of all of those; live and recorded |
| Studio mode | Yes | Yes (Next / Go Live) |
| Announcements | Lower third, full screen; text, image, countdown | Same, kept in the recording |
| Camera effects | Chroma key, colour, background removal | Same (Vision segmentation, no frame or shadow when cut out) |
| Smart zoom | Zooms from clicks, editable timeline | Same, plus motion blur and pointer re-rendering in the editor |
| Editor | Preview window, zoom timeline | Clips, split, speed, trim, zooms, look, undo, captions, blur regions, music |
| Export | MP4/MOV, HEVC/H.264/ProRes, GIF | Same; plus .srt captions |
| Mic | Filters (see below), monitoring | Monitoring (headphones button), enhance (low cut, voice isolation, gate, compressor) |
| Replay buffer | Save last N seconds | Same (15 s to 5 min, ⇧⌘S) |
| Streaming | RTMP/RTMPS, SRT (AES), WHIP | RTMP/RTMPS and SRT (AES), checked against ffmpeg |
| Stream key | Keychain | Keychain |
| Global shortcuts | Configurable | Configurable |
| Permissions | Onboarding with live state | Welcome sheet with live state and stale-grant help |
| Quit while recording | Finishes the file first | Finishes the file first |
| Low disk | Checks before and during | Won't start under 2 GB free; stops cleanly under 1 GB |
| Output latency | System audio shifted by the output latency | Same (CoreAudio latency at recording start) |
| Device frames | None | Window, browser, laptop (drawn, no artwork) |

## Missing in Swift

| Feature | Rust | Effort to add | Matters for removal? |
|---|---|---|---|
| WHIP streaming | WebRTC via the str0m crate | Large: needs a WebRTC stack (ICE, DTLS, SRTP) | Only if you stream to WHIP endpoints |
| Live mic filters | RNNoise, gate, 3-band EQ, de-esser, compressor applied while recording | Partly done: low cut, gate and compressor while recording (Settings › Audio); EQ and de-esser missing | Mostly covered |
| RNNoise | nnnoiseless | Medium: vendor a C or Swift port | Apple voice isolation covers most of it |
| Per-app system audio | Record only some apps, or all but some | Small: `SCContentFilter` with included/excluded apps | Nice to have |
| Separate audio tracks option, gains in dB | Yes | Small (Swift records system and mic as separate tracks already; volumes are in the editor) | No |
| Several stream destinations at once | `stream_extra` | Small: the shared encode can feed more outputs | Only if you multistream |
| Stream settings | Resolution, bitrate (auto), CBR, keyframe interval, audio bitrate, HEVC | Mostly done: size, bitrate, keyframes, near-CBR; missing auto bitrate, audio bitrate, HEVC | No |
| Recording quality settings | Bitrate, quality presets, HDR | Small to medium (HDR) | HDR only |
| Floating recording controls | Small bar with stop, timer, mute, pause, restart, delete | Small | Convenience |
| CLI | `record`, `stop`, `pause`, `resume`, `save-replay`, `devices`, `permissions`, `stream-key`, `doctor`, `play`, `probe` | Medium | Only if you script it |
| Doctor report | Hardware, permissions, encoders, devices, disk | Small | Support |
| Synthetic test source, probe | For self-tests without permissions | Small | Development only |
| More global shortcuts | Record, pause, save replay, go live, next scene, previous scene, studio transition | Small: Swift has record and pause only (save replay is a menu shortcut, so only while the app is in front) | If you drive scenes or streams from the keyboard |
| Transition styles | Cut, fade or move, with a duration in ms | Small: Swift always glides at a fixed duration | Nice to have |
| Camera resolution | 720p, 1080p, 4K | Small: Swift uses the `.high` preset | If you want a 4K camera |
| Record one app | Every window of one app on the display, and nothing else | Small: `SCContentFilter(display:including:)` | Nice to have |
| Show SimpleRecord in captures | Leave its own windows in (for demos) | Small: Swift always leaves the app out | Rarely |
| Menu bar timer | Red icon with the elapsed time while recording | Small: Swift switches the icon only | Convenience |
| Microphone by name | Finds the mic again by name if its ID changes | Small | Edge case (some USB mics) |
| Replay memory use | Shows seconds held and memory used | Small | No |

The last eight rows came from a second pass over every Rust module (settings, shortcuts,
UI, menu bar, controls, dock, player) on 2026-11-30.

## Before removing the Rust app

1. Try both apps on a Mac for a normal session: record, edit, export, stream.
2. Decide which "Missing" rows must be done first. Stream settings, live mic cleanup
   and output latency are now done; RNNoise, WHIP and the CLI remain.
3. Move the release pipeline (DMG, signing, notarisation, appcast) to `apple/scripts`.
4. Then delete `src/`, `zerorec/`, `vendor/`, `Cargo.*`, `build.rs`, and update the README.
