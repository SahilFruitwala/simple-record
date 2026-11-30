import AppKit
import Foundation
import SimpleRecordKit

/// Watches the cursor, clicks and key presses for smart zoom. Clicks are
/// counted between frames, so a trackpad tap shorter than a frame still
/// counts. Key presses need Accessibility; without it only clicks are seen.
public final class InputTracker: @unchecked Sendable {
    private var monitors: [Any] = []
    private let lock = NSLock()
    private var clicks = 0
    private var keys = 0
    private var down = false

    public init() {}

    public func start() {
        stop()
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp]
        let handler: (NSEvent) -> Void = { [weak self] e in self?.handle(e) }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mouse.union(.keyDown), handler: handler) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mouse.union(.keyDown), handler: { e in handler(e); return e }) {
            monitors.append(m)
        }
    }

    public func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private func handle(_ e: NSEvent) {
        lock.lock(); defer { lock.unlock() }
        switch e.type {
        case .leftMouseDown: clicks += 1; down = true
        case .leftMouseUp: down = false
        case .keyDown: keys += 1
        default: break
        }
    }

    /// The cursor now, relative to `displayID` (0-1 from its top left), and
    /// what happened since the last sample.
    public func sample(t: Double, displayID: CGDirectDisplayID) -> CursorSample {
        let p = NSEvent.mouseLocation // global, bottom-left origin of the main display
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let q = CGPoint(x: p.x, y: mainHeight - p.y) // global, top-left origin
        let b = CGDisplayBounds(displayID)
        lock.lock()
        let s = CursorSample(t: t, x: (q.x - b.minX) / max(b.width, 1), y: (q.y - b.minY) / max(b.height, 1),
                             down: down, click: clicks > 0, key: keys > 0)
        clicks = 0
        keys = 0
        lock.unlock()
        return s
    }
}
