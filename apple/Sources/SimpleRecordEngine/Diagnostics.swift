import Foundation
import OSLog

/// Where SimpleRecord logs (Console.app: subsystem com.heyfabrika.rec.native),
/// and the report Help > Report a Problem saves.
public enum Log {
    public static let subsystem = "com.heyfabrika.rec.native"
    public static let app = Logger(subsystem: subsystem, category: "app")
    public static let record = Logger(subsystem: subsystem, category: "record")
    public static let export = Logger(subsystem: subsystem, category: "export")

    /// Writes this run's log, the system, the settings as given (leave private
    /// details out first) and the last crash to a text file in `folder`.
    public static func report(into folder: URL, settings: String, system: String = "", crash: URL? = nil) throws -> URL {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let entries = try store.getEntries(matching: NSPredicate(format: "subsystem == %@", subsystem))
        let f = ISO8601DateFormatter()
        var text = """
        SimpleRecord problem report
        Date: \(f.string(from: Date()))
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev")

        \(system)

        Settings:
        \(settings)

        Log:

        """
        for case let e as OSLogEntryLog in entries {
            text += "\(f.string(from: e.date)) [\(e.category)] \(e.composedMessage)\n"
        }
        if let crash, let c = try? String(contentsOf: crash, encoding: .utf8) {
            text += "\nLast crash (\(crash.lastPathComponent)):\n\(c.prefix(200_000))\n"
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("SimpleRecord Report \(Int(Date().timeIntervalSince1970)).txt")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
