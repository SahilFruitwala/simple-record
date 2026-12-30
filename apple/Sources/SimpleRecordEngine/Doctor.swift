@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import VideoToolbox

/// What a problem report and `SimpleRecord doctor` say about this Mac:
/// hardware, permissions, encoders, devices and disk. No stream keys,
/// passwords or file contents.
public enum Doctor {
    public static func report(outputFolder: URL) async -> String {
        var lines: [String] = []
        func add(_ s: String) { lines.append(s) }

        add("System")
        add("  macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        add("  Model: \(sysctl("hw.model") ?? "?"), \(sysctl("machdep.cpu.brand_string") ?? "Apple silicon")")
        add("  Memory: \(ByteCountFormatter.string(fromByteCount: Int64(ProcessInfo.processInfo.physicalMemory), countStyle: .memory))")
        add("  App: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev") (\(Bundle.main.bundleIdentifier ?? "no bundle"))")

        add("")
        add("Permissions")
        add("  Screen Recording: \(CGPreflightScreenCaptureAccess() ? "allowed" : "not allowed")")
        add("  Camera: \(describe(AVCaptureDevice.authorizationStatus(for: .video)))")
        add("  Microphone: \(describe(AVCaptureDevice.authorizationStatus(for: .audio)))")

        add("")
        add("Encoders")
        for (name, codec) in [("HEVC", kCMVideoCodecType_HEVC), ("H.264", kCMVideoCodecType_H264),
                              ("ProRes 422", kCMVideoCodecType_AppleProRes422)] {
            add("  \(name): \(encoder(codec))")
        }

        add("")
        add("Displays")
        // Asking ScreenCaptureKit without permission would prompt for it.
        if CGPreflightScreenCaptureAccess(), let displays = try? await ScreenCapture.displays() {
            for d in displays { add("  \(d.id): \(d.name), \(d.width)×\(d.height)") }
        } else {
            add("  (needs Screen Recording permission)")
        }
        add("Cameras")
        for c in CameraCapture.cameras() { add("  \(c.name)") }
        add("Microphones")
        for m in CameraCapture.microphones() { add("  \(m.name)") }

        add("")
        add("Disk")
        let probe = FileManager.default.fileExists(atPath: outputFolder.path) ? outputFolder : outputFolder.deletingLastPathComponent()
        if let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey, .volumeTotalCapacityKey]),
           // The first is zero on disks that aren't APFS.
           let free = [v.volumeAvailableCapacityForImportantUsage, v.volumeAvailableCapacity.map(Int64.init)].compactMap({ $0 }).max() {
            add("  Free where recordings go: \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))"
                + (v.volumeTotalCapacity.map { " of \(ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file))" } ?? ""))
        } else {
            add("  Free space unknown")
        }
        return lines.joined(separator: "\n")
    }

    /// The newest crash report macOS wrote for this app, if any (from
    /// ~/Library/Logs/DiagnosticReports), and when.
    public static func lastCrashReport(since: Date? = nil) -> (url: URL, date: Date)? {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
        let name = ProcessInfo.processInfo.processName
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])
        else { return nil }
        return files
            .filter { $0.lastPathComponent.hasPrefix(name) && ["ips", "crash"].contains($0.pathExtension) }
            .compactMap { u in (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map { (u, $0) } }
            .filter { since == nil || $0.1 > since! }
            .max { $0.1 < $1.1 }
            .map { (url: $0.0, date: $0.1) }
    }

    private static func describe(_ s: AVAuthorizationStatus) -> String {
        switch s {
        case .authorized: "allowed"
        case .denied: "denied"
        case .restricted: "restricted"
        case .notDetermined: "not asked yet"
        @unknown default: "unknown"
        }
    }

    private static func encoder(_ codec: CMVideoCodecType) -> String {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return "unknown" }
        let mine = encoders.filter { ($0[kVTVideoEncoderList_CodecType as String] as? NSNumber)?.uint32Value == codec }
        if mine.isEmpty { return "none" }
        let hardware = mine.contains { $0[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool == true }
        return hardware ? "hardware" : "software"
    }

    private static func sysctl(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }
}
