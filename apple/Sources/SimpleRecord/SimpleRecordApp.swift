import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

@main
struct SimpleRecordApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel

    init() {
        // `SimpleRecord <command>` runs the command and exits here.
        CommandLineTool.runIfCommand()
        let model = AppModel()
        _model = State(initialValue: model)
        AppDelegate.model = model
    }

    var body: some SwiftUI.Scene {
        Window("SimpleRecord", id: "main") {
            ContentView()
                .environment(model)
                .background(WindowReader { model.mainWindow = $0 })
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
            if model.status.recording {
                // Red while recording, with the time recorded.
                Image(nsImage: MenuBarIcon.recording)
                Text(Timecode.short(model.status.elapsed)).monospacedDigit()
            } else {
                Image(systemName: "record.circle")
            }
        }

        Settings {
            SettingsView().environment(model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the app so quitting can finish a recording first.
    static var model: AppModel?
    private var quitting = false

    /// Also asked when logging out, restarting or shutting down: macOS waits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = Self.model, model.mustFinishBeforeQuitting else { return .terminateNow }
        // Asked again while the files are finished: the answer is on its way.
        guard !quitting else { return .terminateLater }
        quitting = true
        Task { @MainActor in
            await model.prepareToQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        // Here and not in the window, which can be closed and opened again.
        Task { @MainActor in await Self.model?.launch() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// The Dock icon: the floating controls count as a window for macOS, but
    /// not for someone looking for SimpleRecord.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if sender.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) { return true }
        guard hasVisibleWindows, let show = Self.model?.showMainWindow else { return true }
        show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.model?.noteQuit()
    }
}

/// Tells which window a view is in.
struct WindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(found: found) }
    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        private let found: (NSWindow?) -> Void

        init(found: @escaping (NSWindow?) -> Void) {
            self.found = found
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Leaving a window says nothing about it being closed.
            if let window { found(window) }
        }
    }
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
                .disabled(model.finishing)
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
        .respectsReduceMotion()
        .task {
            let files = ProjectFiles(url)
            do {
                switch files.state {
                case .complete: break
                case .recording: throw EngineError("This is still being recorded. Stop the recording to open it.")
                case .unfinished: _ = try await RecordingRecovery.recover(files)
                }
                model = try EditorModel(files: files)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct MenuBarContent: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button(model.status.recording ? "Stop Recording" : "Start Recording") { model.toggleRecording() }
            .disabled(model.finishing)
        if model.status.recording {
            Button(model.status.paused ? "Resume" : "Pause") { model.togglePause() }
            if model.settings.microphone {
                Button(model.micMuted ? "Unmute Microphone" : "Mute Microphone") { model.micMuted.toggle() }
            }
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
            .background(Theme.stage.ignoresSafeArea())

            RecorderInspector()
                .frame(width: Theme.inspectorWidth)
                .background(.ultraThinMaterial)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 1).ignoresSafeArea() }
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if !model.unfinished.isEmpty {
                    RecoveryBanner(files: model.unfinished, busy: model.recovering,
                                   recover: { model.recoverUnfinished() }, dismiss: { model.leaveUnfinished() })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if model.crashedLastTime {
                    CrashBanner(report: { model.reportProblem() }, dismiss: { model.crashedLastTime = false })
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.bottom, 90)
        }
        .overlay(alignment: .top) { TopBanners().padding(.top, 10) }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.error)
        .onAppear {
            model.openProject = { url in openWindow(id: "editor", value: url) }
            model.showMainWindow = {
                openWindow(id: "main")
                NSApp.activate()
            }
        }
        .sheet(isPresented: $model.showWelcome) {
            WelcomeView().environment(model).respectsReduceMotion()
                // An open sheet blocks quitting by default: its own Restart
                // button, macOS's Quit & Reopen and logging out.
                .background(WindowReader { $0?.preventsApplicationTerminationWhenModal = false })
        }
        .preferredColorScheme(.dark)
        .respectsReduceMotion()
    }
}

/// Messages at the top of the window: what went wrong, and what was brought
/// over from the earlier app.
struct TopBanners: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 8) {
            if let e = model.error {
                ErrorBanner(message: e) { withAnimation(.smooth) { model.error = nil } }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let i = model.imported {
                ImportBanner(notCarried: i.notCarried) { withAnimation(.smooth) { model.imported = nil } }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }
}

/// Once, after taking over the earlier app's settings.
struct ImportBanner: View {
    let notCarried: [String]
    let dismiss: () -> Void
    @State private var showList = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
            Text("Your settings from the earlier SimpleRecord are here.").lineLimit(2)
            if !notCarried.isEmpty {
                Button("What’s Different…") { showList = true }
                    .popover(isPresented: $showList) { list }
            }
            CloseButton(label: "Dismiss", action: dismiss)
        }
        .bannerStyle()
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Not brought over").font(.headline)
            ForEach(Array(notCarried.enumerated()), id: \.offset) { _, line in
                Text(line).fixedSize(horizontal: false, vertical: true)
            }
            Text("The earlier app keeps its own settings. Stream keys stay with it until you choose to use them, on the Live page.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
    }
}

/// The small cross that closes a banner.
struct CloseButton: View {
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").frame(width: 20, height: 20).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(label)
        .accessibilityLabel(label)
    }
}

private extension View {
    func bannerStyle() -> some View {
        font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.25), radius: 12, y: 4)
    }
}

/// Recordings cut off by a crash or power loss: offers to recover them.
struct RecoveryBanner: View {
    let files: [ProjectFiles]
    let busy: Bool
    let recover: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "bandage.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(files.count == 1 ? "A recording was cut off before it was finished." :
                "\(files.count) recordings were cut off before they were finished.").lineLimit(2)
            if busy {
                ProgressView().controlSize(.small).accessibilityLabel("Recovering")
            } else {
                Button("Recover", action: recover)
                CloseButton(label: "Leave As It Is", action: dismiss)
            }
        }
        .bannerStyle()
    }
}

/// After a crash: offers to save a report (with macOS's crash log).
struct CrashBanner: View {
    let report: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text("SimpleRecord quit unexpectedly last time. Reporting it helps fix it.").lineLimit(2)
            Button("Save Report…", action: report)
            CloseButton(label: "Dismiss", action: dismiss)
        }
        .bannerStyle()
    }
}

struct ErrorBanner: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).accessibilityHidden(true)
            Text(message).lineLimit(3)
            CloseButton(label: "Dismiss", action: dismiss)
        }
        .bannerStyle()
    }
}

/// The recorder's inspector: five pages behind icon tabs, so the controls
/// for one job are together and the rest are out of the way.
struct RecorderInspector: View {
    @Environment(AppModel.self) private var model
    @AppStorage("recorderTab") private var tab: RecorderTab = .scene

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                InspectorTabBar(selection: $tab, symbol: \.symbol, name: \.name)
                Text(tab.name)
                    .font(.system(size: Theme.title, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch tab {
                    case .scene:
                        ScenesPanel()
                        inspector([.scene])
                        StudioPanel()
                    case .camera: inspector([.camera])
                    case .style: inspector([.style])
                    case .layers:
                        inspector([.layers])
                        AnnouncePanel()
                    case .live: LivePanel()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 24)
                .id(tab)
            }
            .scrollIndicators(.automatic)
        }
    }

    private func inspector(_ pages: Set<LookPage>) -> some View {
        @Bindable var model = model
        return LookInspector(look: model.studio ? $model.nextLook : $model.settings.look,
                             hasCamera: model.settings.camera, cameras: model.cameras,
                             cameraID: $model.settings.cameraID, lockCanvas: model.status.recording,
                             feeds: model.feedChoices, pages: pages)
    }
}

/// The menu bar's recording icon: drawn red (menu bar symbols are
/// templates, which macOS tints black or white).
enum MenuBarIcon {
    @MainActor static let recording: NSImage = {
        let config = NSImage.SymbolConfiguration(paletteColors: [.systemRed])
        let image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")?
            .withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = false
        return image
    }()
}
