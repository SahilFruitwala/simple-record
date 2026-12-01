import AppKit
import AVFoundation
import CoreGraphics
import SimpleRecordEngine
import SimpleRecordKit

/// `SimpleRecord <command>` from a terminal or script (the binary inside the
/// app: SimpleRecord.app/Contents/MacOS/SimpleRecord). Commands for a
/// recording go to the running app; the rest answer by themselves.
enum CommandLineTool {
    static let commandName = Notification.Name("com.heyfabrika.rec.native.command")
    static let replyName = Notification.Name("com.heyfabrika.rec.native.reply")

    static let usage = """
    Usage: SimpleRecord [command]

    Without a command, SimpleRecord opens. Options for opening:
      --record              start recording as soon as the screen is ready
      --settings            open Settings

    Commands for the running app (it is opened if needed for record):
      record [--for SECS]   start recording (and stop after SECS)
      stop                  stop recording; prints the project
      pause, resume         pause or resume the recording
      toggle                start or stop recording
      save-replay           save the replay buffer
      stream                go live or stop streaming
      mute, unmute          the microphone

    By themselves:
      devices               displays, windows, cameras and microphones
      permissions           Screen Recording, Camera and Microphone access
      doctor                this Mac, permissions, encoders, devices and disk
      stream-key URL        store the stream key for URL (read from stdin)
      help                  this text
    """

    /// The commands handled here; anything else (Xcode's and macOS's own
    /// launch arguments, the launch flags) opens the app.
    static let commands: Set<String> = ["record", "stop", "pause", "resume", "toggle", "save-replay", "stream",
                                        "mute", "unmute", "devices", "permissions", "doctor", "stream-key",
                                        "help", "--help", "-h"]

    /// Runs a command and exits, or returns to open the app.
    static func runIfCommand() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let cmd = args.first, commands.contains(cmd) else { return }
        exit(run(cmd, Array(args.dropFirst())))
    }

    private static func run(_ cmd: String, _ rest: [String]) -> Int32 {
        switch cmd {
        case "help", "--help", "-h":
            print(usage)
            return 0
        case "devices":
            return blocking { await devices() }
        case "permissions":
            print("Screen Recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "not allowed")")
            print("Camera: \(AVCaptureDevice.authorizationStatus(for: .video) == .authorized ? "allowed" : "not allowed")")
            print("Microphone: \(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized ? "allowed" : "not allowed")")
            return CGPreflightScreenCaptureAccess() ? 0 : 1
        case "doctor":
            return blocking {
                let folder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("SimpleRecord")
                print(await Doctor.report(outputFolder: folder))
                return 0
            }
        case "stream-key":
            guard let url = rest.first else {
                FileHandle.standardError.write(Data("stream-key needs the stream URL\n".utf8))
                return 2
            }
            let key = readLine(strippingNewline: true) ?? ""
            Keychain.set(key, for: url)
            print(key.isEmpty ? "Removed the key for \(url)" : "Saved the key for \(url) in the keychain")
            return 0
        default:
            return send(cmd, rest)
        }
    }

    /// Sends a command to the running app (opening it for `record`) and
    /// waits for its answer.
    private static func send(_ cmd: String, _ rest: [String]) -> Int32 {
        var message = cmd
        if cmd == "record", let i = rest.firstIndex(of: "--for"), i + 1 < rest.count, let secs = Double(rest[i + 1]) {
            message += " \(secs)"
        }
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }.isEmpty
        if !running {
            guard cmd == "record" || cmd == "toggle" else {
                FileHandle.standardError.write(Data("SimpleRecord isn't running\n".utf8))
                return 1
            }
            // Open the app recording; `--for` is sent once it's up.
            let config = NSWorkspace.OpenConfiguration()
            config.arguments = ["--record"]
            config.activates = false
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in }
            if !message.contains(" ") { print("Opening SimpleRecord to record"); return 0 }
            RunLoop.main.run(until: Date().addingTimeInterval(4))
        }
        let box = AnswerBox()
        let center = DistributedNotificationCenter.default()
        let token = center.addObserver(forName: replyName, object: nil, queue: .main) { n in box.value = n.object as? String }
        center.postNotificationName(commandName, object: message, userInfo: nil, deliverImmediately: true)
        let deadline = Date().addingTimeInterval(cmd == "stop" ? 60 : 5)
        while box.value == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        center.removeObserver(token)
        guard let answer = box.value else {
            FileHandle.standardError.write(Data("No answer from SimpleRecord\n".utf8))
            return 1
        }
        if answer.hasPrefix("error: ") {
            FileHandle.standardError.write(Data((answer + "\n").utf8))
            return 1
        }
        print(answer)
        return 0
    }

    private static func devices() async -> Int32 {
        print("Displays:")
        // Asking ScreenCaptureKit without permission would prompt for it.
        let allowed = CGPreflightScreenCaptureAccess()
        if allowed, let displays = try? await ScreenCapture.displays() {
            for d in displays { print("  \(d.id)\t\(d.name)\t\(d.width)×\(d.height)") }
            print("Windows:")
            for w in (try? await ScreenCapture.windows()) ?? [] { print("  \(w.id)\t\(w.label)") }
        } else {
            print("  (needs Screen Recording permission)")
        }
        print("Cameras:")
        for c in CameraCapture.cameras() { print("  \(c.id)\t\(c.name)") }
        print("Microphones:")
        for m in CameraCapture.microphones() { print("  \(m.id)\t\(m.name)") }
        return 0
    }

    /// Runs async work to the end from synchronous code (before the app runs).
    private static func blocking(_ work: @escaping @Sendable () async -> Int32) -> Int32 {
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            box.value = await work()
            done.signal()
        }
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return box.value
    }

    private final class ResultBox: @unchecked Sendable { var value: Int32 = 0 }
    private final class AnswerBox: @unchecked Sendable { var value: String? }
}

extension AppModel {
    /// Listens for commands from `SimpleRecord <command>`.
    func listenForCommands() {
        DistributedNotificationCenter.default().addObserver(forName: CommandLineTool.commandName, object: nil,
                                                            queue: .main) { [weak self] n in
            let message = n.object as? String ?? ""
            MainActor.assumeIsolated { self?.handle(command: message) }
        }
    }

    private func reply(_ s: String) {
        DistributedNotificationCenter.default().postNotificationName(CommandLineTool.replyName, object: s,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    private func handle(command message: String) {
        let parts = message.split(separator: " ").map(String.init)
        guard let cmd = parts.first else { return }
        switch cmd {
        case "record", "toggle":
            if cmd == "toggle" && status.recording { handle(command: "stop"); return }
            guard !status.recording else { reply("error: already recording"); return }
            start()
            guard session.status.recording else { reply("error: \(error ?? "couldn't start")"); return }
            if parts.count > 1, let secs = Double(parts[1]), secs > 0 {
                Task {
                    try? await Task.sleep(for: .seconds(secs))
                    if self.status.recording { self.stop() }
                }
                reply("Recording for \(Int(secs)) s")
            } else {
                reply("Recording")
            }
        case "stop":
            guard status.recording else { reply("error: not recording"); return }
            Task {
                if let files = await finishRecording(open: false) { reply(files.folder.path) } else { reply("error: \(error ?? "couldn't stop")") }
            }
        case "pause", "resume":
            guard status.recording else { reply("error: not recording"); return }
            session.setPaused(cmd == "pause")
            reply(cmd == "pause" ? "Paused" : "Recording")
        case "save-replay":
            guard replayOn else { reply("error: the replay buffer is off"); return }
            saveReplay()
            reply("Saving the replay to \(outputFolder.path)")
        case "stream":
            toggleStreaming()
            reply(session.streaming ? "Streaming" : "Stopped streaming")
        case "mute", "unmute":
            micMuted = cmd == "mute"
            reply(micMuted ? "Microphone muted" : "Microphone on")
        default:
            reply("error: unknown command \(cmd)")
        }
    }
}
