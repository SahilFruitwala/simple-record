import Combine
import ApplicationServices
import AVFoundation
import SwiftUI

/// The permissions SimpleRecord uses, their state, and how to grant them.
enum Permission: String, CaseIterable, Identifiable {
    case screen, microphone, camera, accessibility
    var id: String { rawValue }

    var title: String {
        switch self {
        case .screen: "Screen Recording"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .accessibility: "Accessibility"
        }
    }

    var why: String {
        switch self {
        case .screen: "Required. Records your screen and system audio."
        case .microphone: "Records your voice."
        case .camera: "Records your webcam."
        case .accessibility: "Optional. Lets smart zoom see typing, so zooms stay in while you type."
        }
    }

    var symbol: String {
        switch self {
        case .screen: "rectangle.dashed.badge.record"
        case .microphone: "mic.fill"
        case .camera: "video.fill"
        case .accessibility: "keyboard"
        }
    }

    var granted: Bool {
        switch self {
        case .screen: CGPreflightScreenCaptureAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        case .accessibility: AXIsProcessTrusted()
        }
    }

    /// Asked once and turned down: only System Settings can change it.
    var denied: Bool {
        switch self {
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .denied
        case .camera: AVCaptureDevice.authorizationStatus(for: .video) == .denied
        default: false
        }
    }

    var settingsURL: URL? {
        let pane = switch self {
        case .screen: "Privacy_ScreenCapture"
        case .microphone: "Privacy_Microphone"
        case .camera: "Privacy_Camera"
        case .accessibility: "Privacy_Accessibility"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// Shows the system prompt (or System Settings when it can't).
    func request() async {
        switch self {
        case .screen:
            if !CGRequestScreenCaptureAccess(), let url = settingsURL { NSWorkspace.shared.open(url) }
        case .microphone, .camera:
            if denied, let url = settingsURL { NSWorkspace.shared.open(url); return }
            _ = await AVCaptureDevice.requestAccess(for: self == .camera ? .video : .audio)
        case .accessibility:
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            if !AXIsProcessTrustedWithOptions(options), let url = settingsURL { NSWorkspace.shared.open(url) }
        }
    }
}

/// First run, and whenever Screen Recording is missing: each permission
/// with its state and a button.
struct WelcomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var states: [Permission: Bool] = [:]
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Welcome to SimpleRecord").font(.largeTitle.weight(.semibold))
                Text("Record now, polish later: zooms, a smooth pointer and motion blur are added after you stop.")
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 10) {
                ForEach(Permission.allCases) { p in row(p) }
            }
            if states[.screen] == false {
                Label("Already switched on in System Settings? That switch belongs to an older build. Select SimpleRecord there, remove it with the − button, then allow it again and restart.", systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Restart SimpleRecord") { relaunch() }
                    .help("macOS applies Screen Recording after a restart")
                Spacer()
                Button(states[.screen] == true ? "Get Started" : "Continue Without Screen Recording") {
                    UserDefaults.standard.set(true, forKey: "welcomed")
                    dismiss()
                    Task { await model.restartSources() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(28)
        .frame(width: 560)
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
    }

    private func row(_ p: Permission) -> some View {
        let on = states[p] ?? false
        return HStack(spacing: 14) {
            Image(systemName: p.symbol)
                .font(.title2)
                .frame(width: 36)
                .foregroundStyle(on ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.title).font(.headline)
                Text(p.why).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if on {
                Label("Allowed", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Button(p.denied ? "Open Settings" : "Allow…") { Task { await p.request(); refresh() } }
                    .buttonStyle(.bordered)
                    .tint(p == .screen ? .accentColor : nil)
            }
        }
        .padding(12)
        .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: on)
    }

    private func refresh() {
        for p in Permission.allCases { states[p] = p.granted }
        model.screenAccess = states[.screen] ?? false
    }

    private func relaunch() {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }
}
