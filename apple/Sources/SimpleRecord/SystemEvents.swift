import AppKit
@preconcurrency import AVFoundation

/// What happens to the Mac that a recording has to know about.
@MainActor
final class SystemEvents {
    enum Event {
        /// Going to sleep: whatever must be saved has to be saved before this returns.
        case sleep
        case wake
        /// Fast user switching: another user's session is in front, or ours again.
        case switchedOut, switchedIn
        case displaysChanged
        /// A camera or microphone, by unique ID.
        case deviceConnected(String), deviceGone(String)
        case becameActive
    }

    private let handle: @MainActor (Event) -> Void

    /// Listens for as long as the app runs.
    init(_ handle: @escaping @MainActor (Event) -> Void) {
        self.handle = handle
        let workspace = NSWorkspace.shared.notificationCenter
        listen(workspace, NSWorkspace.willSleepNotification) { _ in .sleep }
        listen(workspace, NSWorkspace.didWakeNotification) { _ in .wake }
        listen(workspace, NSWorkspace.sessionDidResignActiveNotification) { _ in .switchedOut }
        listen(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { _ in .switchedIn }
        listen(.default, NSApplication.didChangeScreenParametersNotification) { _ in .displaysChanged }
        listen(.default, NSApplication.didBecomeActiveNotification) { _ in .becameActive }
        // By name: these constants were renamed between SDKs.
        listen(.default, Notification.Name("AVCaptureDeviceWasConnectedNotification")) { n in
            .deviceConnected((n.object as? AVCaptureDevice)?.uniqueID ?? "")
        }
        listen(.default, Notification.Name("AVCaptureDeviceWasDisconnectedNotification")) { n in
            .deviceGone((n.object as? AVCaptureDevice)?.uniqueID ?? "")
        }
    }

    private func listen(_ center: NotificationCenter, _ name: Notification.Name,
                        _ event: @escaping @Sendable (Notification) -> Event) {
        // No queue: macOS waits for the sleep handler only while it runs.
        _ = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] n in
            let e = event(n)
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.handle(e) }
            } else {
                Task { @MainActor in self?.handle(e) }
            }
        }
    }
}
