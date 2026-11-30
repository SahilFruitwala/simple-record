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
                .task {
                    AppDelegate.model = model
                    await model.launch()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 760)
        .commands { AppCommands(model: model) }

        WindowGroup("Editor", id: "editor", for: URL.self) { $url in
            if let url {
                EditorRoot(url: url).environment(model)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)

        MenuBarExtra {
            MenuBarContent().environment(model)
        } label: {
            Image(systemName: model.status.recording ? "record.circle.fill" : "record.circle")
        }

        Settings {
            SettingsView().environment(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the app so quitting can finish a recording first.
    @MainActor static var model: AppModel?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = MainActor.assumeIsolated({ Self.model }),
              MainActor.assumeIsolated({ model.status.recording || model.session.streaming }) else { return .terminateNow }
        Task { @MainActor in
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct AppCommands: Commands {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Open Project…") {
                if let url = chooseProject(in: model.outputFolder) { openWindow(id: "editor", value: url) }
            }
            .keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(model.recentProjects, id: \.self) { url in
                    Button(url.deletingPathExtension().lastPathComponent) { openWindow(id: "editor", value: url) }
                }
            }
            .disabled(model.recentProjects.isEmpty)
            Divider()
            Button("Record Area…") { model.chooseRegion() }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(model.status.recording)
            Button("Record Whole Display") { model.settings.region = nil }
                .disabled(model.status.recording || model.settings.region == nil)
            Divider()
            Button(model.status.recording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button(model.status.paused ? "Resume" : "Pause") { model.togglePause() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(!model.status.recording)
            Divider()
            Button("Save Replay") { model.saveReplay() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!model.replayOn)
        }
        CommandGroup(replacing: .help) {
            Button("Report a Problem…") { model.reportProblem() }
            Button("Permissions…") { model.showWelcome = true }
        }
    }
}

/// Asks for a `.simplerecord` project.
@MainActor
func chooseProject(in folder: URL) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.treatsFilePackagesAsDirectories = false
    panel.directoryURL = folder
    panel.message = "Choose a SimpleRecord project (.simplerecord)"
    guard panel.runModal() == .OK, let url = panel.url, url.pathExtension == ProjectFiles.pathExtension else { return nil }
    return url
}

/// Opens a project; shows why if it can't.
struct EditorRoot: View {
    let url: URL
    @State private var model: EditorModel?
    @State private var failure: String?

    var body: some View {
        Group {
            if let model {
                EditorView(model: model)
            } else if let failure {
                ContentUnavailableView("Can't open \(url.lastPathComponent)", systemImage: "exclamationmark.triangle",
                                       description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .frame(minWidth: 900, minHeight: 600)
        .task {
            do { model = try EditorModel(files: ProjectFiles(url)) } catch { failure = error.localizedDescription }
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.status.recording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
        if model.status.recording {
            Button(model.status.paused ? "Resume" : "Pause") { model.togglePause() }
        }
        Divider()
        Button("Show SimpleRecord") {
            openWindow(id: "main")
            NSApp.activate()
        }
        Button("Reveal Last Project") { model.revealLastProject() }
            .disabled(model.lastProject == nil)
        Divider()
        SettingsLink { Text("Settings…") }
        Button("Quit SimpleRecord") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
}

/// The recording window: the live preview, recording controls and the look
/// new recordings start with.
struct ContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 0) {
            VStack(spacing: 14) {
                PreviewStage().padding(.top, 8)
                ControlBar()
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(LinearGradient(colors: [Color(white: 0.09), Color(white: 0.05)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea())

            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    StudioPanel()
                    LookInspector(look: model.studio ? $model.nextLook : $model.settings.look, hasCamera: model.settings.camera, cameras: model.cameras,
                                  cameraID: $model.settings.cameraID, lockCanvas: model.status.recording,
                                  feeds: model.feedChoices)
                    AnnouncePanel()
                    LivePanel()
                    if !model.recentProjects.isEmpty {
                        InspectorSection("Recent") {
                            ForEach(model.recentProjects.prefix(5), id: \.self) { url in
                                Button { openWindow(id: "editor", value: url) } label: {
                                    Label(url.deletingPathExtension().lastPathComponent, systemImage: "film")
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(18)
            }
            .scrollIndicators(.never)
            .frame(width: 320)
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
        .onAppear { model.openProject = { url in openWindow(id: "editor", value: url) } }
        .sheet(isPresented: $model.showWelcome) { WelcomeView().environment(model) }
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
