import AppKit
import SimpleRecordKit
import SwiftUI

/// A small floating bar shown while a recording runs: stop with the time,
/// mute, pause, restart, delete and a way back to SimpleRecord. It floats over
/// every app and space, can be dragged anywhere, and is never captured (it
/// belongs to SimpleRecord, whose windows are left out of recordings; with
/// "Show SimpleRecord in recordings" on it is still left out by its window).
@MainActor
final class RecordingControlsPanel {
    private var panel: NSPanel?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    /// The panel's window number while it is shown (to keep out of captures).
    var windowID: CGWindowID? { panel.map { CGWindowID($0.windowNumber) } }

    func show() {
        if panel == nil {
            let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 48),
                            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                            backing: .buffered, defer: false)
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.isMovableByWindowBackground = true
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.sharingType = .none
            p.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: RecordingControlsView().environment(model).respectsReduceMotion())
            host.sizingOptions = [.intrinsicContentSize]
            p.contentView = host
            p.setContentSize(host.fittingSize)
            p.setFrameAutosaveName("RecordingControls")
            if !p.setFrameUsingName("RecordingControls"), let screen = NSScreen.main {
                let f = screen.visibleFrame
                p.setFrameOrigin(NSPoint(x: f.midX - p.frame.width / 2, y: f.maxY - p.frame.height - 12))
            }
            panel = p
        }
        panel?.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }
}

struct RecordingControlsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmDelete = false

    var body: some View {
        HStack(spacing: 4) {
            Button { model.stop() } label: {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(Theme.tally)
                        .frame(width: 11, height: 11)
                    Text(Timecode.short(model.status.elapsed))
                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                        .foregroundStyle(model.status.paused ? Color.orange : Theme.ink)
                        .contentTransition(.numericText())
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(Color.white.opacity(0.08), in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Stop recording")
            .accessibilityLabel("Stop recording")
            .accessibilityValue("\(model.status.paused ? "Paused" : "Recording"), \(Timecode.short(model.status.elapsed))")

            bar(model.micMuted ? "mic.slash.fill" : "mic.fill",
                tint: model.micMuted ? .orange : nil,
                help: model.micMuted ? "Unmute the microphone" : "Mute the microphone") { model.micMuted.toggle() }
                .disabled(!model.settings.microphone)
            bar(model.status.paused ? "play.fill" : "pause.fill",
                help: model.status.paused ? "Resume" : "Pause") { model.togglePause() }
            bar("arrow.counterclockwise", help: "Restart: throw this take away and start again") { model.restartRecording() }
            if confirmDelete {
                Button("Delete") {
                    confirmDelete = false
                    model.deleteRecording()
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
                .help("Stop and move this recording to the Trash")
                .accessibilityLabel("Delete this recording")
                .task {
                    // Longer with VoiceOver, which has to find and read it first.
                    let secs = NSWorkspace.shared.isVoiceOverEnabled ? 15 : 3
                    try? await Task.sleep(for: .seconds(secs))
                    confirmDelete = false
                }
            } else {
                bar("trash", help: "Delete this recording") { withAnimation(.snappy) { confirmDelete = true } }
            }
            Divider().frame(height: 18).padding(.horizontal, 2)
            bar("macwindow", help: "Show SimpleRecord") { model.showMainWindow?() }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 7)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(.white.opacity(0.08)))
        .preferredColorScheme(.dark)
        .fixedSize()
        .animation(.snappy, value: model.status.paused)
        .animation(.snappy, value: confirmDelete)
    }

    private func bar(_ symbol: String, tint: Color? = nil, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint ?? Theme.ink)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}
