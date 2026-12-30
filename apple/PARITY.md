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
| Global shortcuts | Record, pause, save replay, go live, next/previous scene, studio transition | Same (Settings › Shortcuts) |
| Transition styles | Cut, fade, move; duration | Same, kept in the project so the editor and export match |
| Camera resolution | 720p, 1080p, 4K | Same, plus Automatic (falls back when the camera can't) |
| Record one app | Every window of one app | Same (capture menu › App) |
| Show SimpleRecord in captures | Option | Same (Settings › Recording) |
| Menu bar timer | Red icon, elapsed time | Same |
| Microphone by name | Found again if its ID changes | Same |
| Replay memory use | Seconds held, memory used | Same (Live panel) |

## Added on 2026-12-01

| Area | Rust | Swift |
|---|---|---|
| Live mic filters | Low cut, RNNoise, gate, 3-band EQ, de-esser, compressor, auto level, each adjustable | Same, each adjustable live (Settings › Audio), except RNNoise; the editor's Enhance adds Apple voice isolation |
| Mic mute | Recording controls | Floating controls, menu bar, Settings › Audio, `SimpleRecord mute` |
| Floating recording controls | Stop and timer, mute, pause, restart, delete | Same, plus back to the app; never captured |
| Per-app system audio | Only some apps, or all but some | Same (Settings › Audio; helpers count as their app) |
| Several stream destinations | Extra destinations | Same, from the shared encode (Live › Also stream to) |
| Stream settings | Auto bitrate, audio bitrate | Same (auto bitrate backs off on a growing send queue) |
| Recording quality | Quality presets, bitrate | Standard, High, Max (Settings › Recording) |
| Custom scenes | Saved scenes, screen and camera placed freely, JSON | Saved scenes (rename, update, duplicate, reorder, delete, import and export JSON), Arrange freely; switches carry the whole scene into the edit |
| CLI | `record`, `stop`, `pause`, `resume`, `save-replay`, `devices`, `permissions`, `stream-key`, `doctor` | Same commands on the app's binary, plus `toggle`, `stream`, `mute`, `unmute`, `record --for SECS` |
| Launch flags | `--record`, `--settings` | Same |
| Crash report | Offered after a crash | Same, with macOS's crash log |
| Doctor | Hardware, permissions, encoders, devices, disk | Same (`SimpleRecord doctor`, and in Report a Problem) |
| Release | DMG, signing | `apple/scripts/package.sh` and the Native release workflow (DMG, sha256, signing, notarisation when set up) |
| Recording cut off by a crash or power loss | The file plays up to about 2 s before the cut | Offered for recovery at the next launch, or when opened |
| Settings of the Rust app | - | Taken over at the first launch; stream keys only when asked for |
| Self-test | Synthetic source | `SimpleRecord selftest` and `apple/scripts/selftest.sh`: record, edit, export, measure the sync |

## Still missing in Swift

| Feature | Rust | Effort to add | Matters for removal? |
|---|---|---|---|
| WHIP streaming | WebRTC via the str0m crate | Large: needs ICE, DTLS-SRTP, RTP and Opus | Left out for now, by decision; can be added later |
| RNNoise | nnnoiseless | Medium: vendor the C library and its model | Apple voice isolation (editor) covers most of it |
| HDR recording | 10-bit HEVC or ProRes, BT.2020 PQ | Medium to large: 10-bit capture, writer and compositor | Only for HDR displays |
| Own encode per destination | Each destination its own size and bitrate | Small to medium | Only if destinations need different sizes |
| HEVC streaming | `stream_codec` | Medium: Enhanced RTMP and HEVC in MPEG-TS | Few services take it |
| Standalone CLI recording | `record` with every option on the command line | Medium | The Swift CLI records with the app's settings |
| CLI `gif`, `zoom`, `play`, `probe` | Yes | Small each; the editor does all of them | Only if you script it |

A second pass over every Rust module (settings, shortcuts, UI, menu bar, controls, dock,
player) on 2026-11-30 found eight more gaps; all are now done (see the last rows of
the first table).

## Before removing the Rust app

1. Try both apps on a Mac for a normal session: record, edit, export, stream.
2. Decide which "Still missing" rows must be done first (RNNoise and HDR are
   the large ones).
3. Release from the Native release workflow (tag `native-v<version>`), then make it
   the main release workflow.
4. Then delete `src/`, `zerorec/`, `vendor/`, `Cargo.*`, `build.rs`, and update the README.
