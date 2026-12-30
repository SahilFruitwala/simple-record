import AppKit
import SimpleRecordEngine
import SimpleRecordKit

/// Covers a display with a dimmed overlay; drag a rectangle to choose what
/// to record. Return or a double-click keeps it, Escape cancels. Calls
/// `done` with the region in points from the display's top left, or nil.
@MainActor
final class RegionPicker {
    private static var current: RegionPicker?
    /// Borderless windows don't get the keyboard unless they say so, and
    /// without it Escape and Return do nothing.
    private final class KeyWindow: NSWindow {
        override var canBecomeKey: Bool { true }
    }
    private let window: NSWindow
    private let done: (CaptureRegion?) -> Void

    static func pick(on displayID: CGDirectDisplayID?, initial: CaptureRegion?, done: @escaping (CaptureRegion?) -> Void) {
        current?.finish(nil)
        let screen = NSScreen.screens.first { $0.displayID == (displayID ?? CGMainDisplayID()) } ?? NSScreen.main
        guard let screen else { done(nil); return }
        current = RegionPicker(screen: screen, initial: initial, done: done)
    }

    private init(screen: NSScreen, initial: CaptureRegion?, done: @escaping (CaptureRegion?) -> Void) {
        self.done = done
        window = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        let view = RegionView(frame: NSRect(origin: .zero, size: screen.frame.size))
        if let r = initial {
            view.selection = NSRect(x: r.x, y: screen.frame.height - r.y - r.height, width: r.width, height: r.height)
        }
        view.onFinish = { [weak self] rect in
            guard let self else { return }
            guard let rect else { self.finish(nil); return }
            let h = screen.frame.height
            let region = CaptureRegion(x: rect.minX, y: h - rect.maxY, width: rect.width, height: rect.height)
                .clamped(toWidth: screen.frame.width, height: h)
            self.finish(region)
        }
        window.contentView = view
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
        NSCursor.crosshair.push()
    }

    private func finish(_ region: CaptureRegion?) {
        NSCursor.pop()
        window.orderOut(nil)
        Self.current = nil
        done(region)
    }
}

private final class RegionView: NSView {
    var selection: NSRect?
    var onFinish: ((NSRect?) -> Void)?
    private var anchor: NSPoint?
    private var moveOffset: NSPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if e.clickCount == 2, selection != nil { onFinish?(selection); return }
        if let s = selection, s.contains(p) {
            moveOffset = NSPoint(x: p.x - s.minX, y: p.y - s.minY)
        } else {
            anchor = p
            selection = NSRect(origin: p, size: .zero)
        }
        needsDisplay = true
    }

    override func mouseDragged(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        if let a = anchor {
            selection = NSRect(x: min(a.x, p.x), y: min(a.y, p.y), width: abs(p.x - a.x), height: abs(p.y - a.y))
        } else if let o = moveOffset, var s = selection {
            s.origin = NSPoint(x: min(max(0, p.x - o.x), bounds.width - s.width),
                               y: min(max(0, p.y - o.y), bounds.height - s.height))
            selection = s
        }
        needsDisplay = true
    }

    override func mouseUp(with e: NSEvent) {
        anchor = nil
        moveOffset = nil
        if let s = selection, s.width < CaptureRegion.minimumSide || s.height < CaptureRegion.minimumSide {
            selection = nil
        }
        needsDisplay = true
    }

    /// The arrow keys move the area, or resize it from its bottom right with
    /// Shift; the first one starts with the middle of the display.
    private func nudge(_ dx: CGFloat, _ dy: CGFloat, resize: Bool) {
        let minimum = CGFloat(CaptureRegion.minimumSide)
        guard var s = selection else {
            selection = bounds.insetBy(dx: bounds.width / 4, dy: bounds.height / 4).integral
            changed()
            return
        }
        if resize {
            let top = s.maxY
            s.size.width = min(max(minimum, s.width + dx), bounds.width - s.minX)
            s.size.height = min(max(minimum, s.height - dy), top)
            s.origin.y = top - s.height
        } else {
            s.origin.x = min(max(0, s.minX + dx), bounds.width - s.width)
            s.origin.y = min(max(0, s.minY + dy), bounds.height - s.height)
        }
        selection = s
        changed()
    }

    private func changed() {
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .layoutArea }
    override func accessibilityLabel() -> String? { "Area to record" }
    override func accessibilityHelp() -> String? {
        "Arrow keys move the area, with Shift they resize it. Return records it, Escape cancels."
    }
    override func accessibilityValue() -> Any? {
        guard let s = selection else { return "None" }
        return "\(Int(s.width)) by \(Int(s.height)) points, \(Int(s.minX)) from the left, \(Int(bounds.height - s.maxY)) from the top"
    }

    override func keyDown(with e: NSEvent) {
        let step: CGFloat = 10
        let resize = e.modifierFlags.contains(.shift)
        switch e.keyCode {
        case 123: nudge(-step, 0, resize: resize)
        case 124: nudge(step, 0, resize: resize)
        case 125: nudge(0, -step, resize: resize)
        case 126: nudge(0, step, resize: resize)
        case 53: onFinish?(nil) // Escape
        case 36, 76: if selection != nil { onFinish?(selection) } // Return, Enter
        default: super.keyDown(with: e)
        }
    }

    override func draw(_ dirty: NSRect) {
        NSColor.black.withAlphaComponent(0.45).setFill()
        bounds.fill()
        let hint: String
        if let s = selection {
            NSGraphicsContext.current?.compositingOperation = .clear
            s.fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: s.insetBy(dx: -1, dy: -1))
            border.lineWidth = 2
            border.stroke()
            label("\(Int(s.width)) × \(Int(s.height))", at: NSPoint(x: s.minX, y: max(8, s.minY - 30)))
            hint = "Return to record this area · drag inside or use the arrows to move · Esc to cancel"
        } else {
            hint = "Drag to choose the area to record, or use the arrow keys · Esc to cancel"
        }
        label(hint, at: NSPoint(x: bounds.midX, y: bounds.maxY - 80), centered: true)
    }

    private func label(_ text: String, at p: NSPoint, centered: Bool = false) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white,
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        var box = NSRect(x: p.x, y: p.y, width: size.width + 20, height: size.height + 10)
        if centered { box.origin.x -= box.width / 2 }
        NSColor.black.withAlphaComponent(0.7).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        (text as NSString).draw(at: NSPoint(x: box.minX + 10, y: box.minY + 5), withAttributes: attrs)
    }
}
