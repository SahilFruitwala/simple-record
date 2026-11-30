import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

@main
struct SimpleRecordApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some SwiftUI.Scene {
        Window("SimpleRecord", id: "main") {
            ContentView()
                .environment(model)
                .task { await model.launch() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1180, height: 760)
        .commands {
            CommandGroup(after: .newItem) {
                Button(model.status.recording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button(model.status.paused ? "Resume" : "Pause") { model.togglePause() }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                    .disabled(!model.status.recording)
                Divider()
                Button("Reveal Last Recording") { model.revealLastRecording() }
                    .disabled(model.lastRecording == nil)
            }
        }

        MenuBarExtra {
            MenuBarContent().environment(model)
        } label: {
            Image(systemName: model.status.recording ? "record.circle.fill" : "record.circle")
                .symbolRenderingMode(model.status.recording ? .multicolor : .monochrome)
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.status.recording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
            .keyboardShortcut("r", modifiers: [.command, .shift])
        if model.status.recording {
            Button(model.status.paused ? "Resume" : "Pause") { model.togglePause() }
        }
        Divider()
        Button("Show SimpleRecord") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Reveal Last Recording") { model.revealLastRecording() }
            .disabled(model.lastRecording == nil)
        Divider()
        SettingsLink { Text("Settings…") }
        Button("Quit SimpleRecord") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            VStack(spacing: 14) {
                PreviewStage()
                    .padding(.top, 8)
                ControlBar()
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                // A dim, slightly warm stage so the picture stands out.
                LinearGradient(colors: [Color(white: 0.09), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }

            Inspector()
                .frame(width: 300)
                .background(.ultraThinMaterial)
                .overlay(alignment: .leading) { Divider().ignoresSafeArea() }
        }
        .overlay(alignment: .top) {
            if let e = model.error {
                ErrorBanner(message: e) { withAnimation(.smooth) { model.error = nil } }
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.error)
        .sheet(item: $model.editing) { r in
            ZoomEditor(recording: r)
                .environment(model)
        }
        .preferredColorScheme(.dark)
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(message).lineLimit(2)
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }
}
