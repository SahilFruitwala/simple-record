import AppKit
import Foundation
import SimpleRecordKit

/// Follows the pointer for one display: where it is, its clicks and key
/// presses (counted between samples, so a tap shorter than a frame still
/// counts), and which image it shows. The capture leaves the real pointer
/// out; the compositor draws this one again, smoothed and at any size.
///
/// Key presses need Accessibility; without it only clicks are seen.
@MainActor
public final class CursorRecorder {
    private var monitors: [Any] = []
    private var clicks = 0
    private var keys = 0
    private var down = false

    /// Pointer images seen so far, by fingerprint.
    private var known: [Int: Int] = [:]
    public private(set) var images: [CursorImage] = []
    /// PNG data of `images`, to save with the project.
    private var pngs: [Data] = []
    private var current = 0
    /// New images, as textures for the live preview.
    public let textures: CursorTextures

    public init(textures: CursorTextures = CursorTextures()) {
        self.textures = textures
        updateImage()
    }

    public func start() {
        stop()
        // Whatever was clicked before belongs to no recording.
        clicks = 0
        keys = 0
        down = false
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .keyDown]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }) { monitors.append(m) }
    }

    public func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
    }

    private func handle(_ e: NSEvent) {
        switch e.type {
        case .leftMouseDown: clicks += 1; down = true
        case .leftMouseUp: down = false
        case .keyDown: keys += 1
        default: break
        }
    }

    /// The pointer now relative to `area` (global points from the top left
    /// of the main display), 0-1 from the area's top left.
    static func position(in area: CGRect) -> Point {
        let p = NSEvent.mouseLocation // global, bottom-left origin of the main display
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        return Point((p.x - area.minX) / max(area.width, 1), (mainHeight - p.y - area.minY) / max(area.height, 1))
    }

    private var isDown: Bool { down || NSEvent.pressedMouseButtons & 1 != 0 }

    /// The pointer and what happened since the last sample. Call once per
    /// frame.
    public func sample(t: Double, area: CGRect) -> CursorSample {
        updateImage()
        let p = Self.position(in: area)
        let s = CursorSample(t: t, x: p.x, y: p.y, down: isDown, click: clicks > 0, key: keys > 0, cursor: current)
        clicks = 0
        keys = 0
        return s
    }

    /// The pointer now, without consuming clicks (for the live preview).
    public func peek(area: CGRect) -> CursorOverlay.Pose {
        updateImage()
        return .init(at: Self.position(in: area), image: current, down: isDown)
    }

    /// Registers the system pointer's image if it's new.
    private func updateImage() {
        guard let cursor = NSCursor.currentSystem else { return }
        let image = cursor.image
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return }
        let hot = cursor.hotSpot
        var h = Hasher()
        h.combine(cg.width); h.combine(cg.height); h.combine(hot.x); h.combine(hot.y)
        if let data = cg.dataProvider?.data as Data? { h.combine(data) }
        let key = h.finalize()
        if let i = known[key] { current = i; return }
        let rep = NSBitmapImageRep(cgImage: cg)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        let i = images.count
        known[key] = i
        images.append(CursorImage(file: "\(i).png", width: image.size.width, height: image.size.height,
                                  hotX: hot.x / max(image.size.width, 1), hotY: hot.y / max(image.size.height, 1)))
        pngs.append(png)
        textures.add(cg, at: i)
        current = i
    }

    /// Writes the images seen into `folder`.
    public func saveImages(to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (c, png) in zip(images, pngs) {
            try png.write(to: folder.appendingPathComponent(c.file))
        }
    }
}
