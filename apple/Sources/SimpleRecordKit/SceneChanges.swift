import Foundation

/// A layout switch made while recording: from `time` (seconds into the
/// recording) the scene and camera bubble are these.
public struct SceneChange: Codable, Hashable, Sendable {
    public var time: Double
    public var scene: SceneTemplate
    public var pip: PipSpec
    /// The whole scene switched to (arrangement, style, layers), when it
    /// was more than a layout or camera change.
    public var look: Look?

    public init(time: Double, scene: SceneTemplate, pip: PipSpec, look: Look? = nil) {
        self.time = time; self.scene = scene; self.pip = pip; self.look = look
    }
}

/// How long a layout switch takes to glide in the edit, in seconds.
public let sceneTransition = 0.5

extension EditProject {
    /// The look in force at recording time `s`: the base look with the last
    /// layout switch at or before `s`.
    public func look(at s: Double) -> Look {
        var l = look
        if let c = sceneChanges.last(where: { $0.time <= s }) {
            if let full = c.look {
                l = l.taking(sceneOf: full)
            } else {
                l.scene = c.scene
                l.pip = c.pip
                l.arrangement = nil
            }
        }
        return l
    }

    /// The switch being animated at `s` and how far along it is (0-1), with
    /// the look it starts from.
    func transition(at s: Double) -> (from: Look, progress: Double)? {
        guard let i = sceneChanges.lastIndex(where: { $0.time <= s }) else { return nil }
        let p = (s - sceneChanges[i].time) / look.transitionSeconds
        guard p < 1 else { return nil }
        let from = look(at: sceneChanges[i].time - 1e-6)
        // A cut is for a new layout; moving the camera bubble still glides.
        if look.transition == .cut, from.layoutDiffers(look(at: sceneChanges[i].time)) { return nil }
        return (from, p)
    }

    /// The resolved frame at recording time `s`, mid-glide during a switch.
    public func frame(at s: Double, width: Double, height: Double) -> Frame {
        let rec = recording
        let to = look(at: s).frame(w: width, h: height, screenAspect: rec.screenAspect,
                                   camAspect: rec.cameraAspect, hasCamera: rec.hasCamera)
        guard let t = transition(at: s) else { return to }
        let from = t.from.frame(w: width, h: height, screenAspect: rec.screenAspect,
                                camAspect: rec.cameraAspect, hasCamera: rec.hasCamera)
        // A fade is for a new layout; moving the camera bubble still glides.
        if look.transition == .fade, t.from.layoutDiffers(look(at: s)) {
            return Frame.crossfade(from, to, easeInOut(t.progress))
        }
        return Frame.blend(from, to, easeInOut(t.progress))
    }
}

extension Frame {
    /// `a` gliding into `b`: layers with the same key move and resize, the
    /// rest fade in or out.
    public static func blend(_ a: Frame, _ b: Frame, _ k: Double) -> Frame {
        var out = b
        out.layers = b.layers.map { lb in
            var l = lb
            if let la = a.layers.first(where: { $0.key == lb.key }) {
                l.rect = Rect(x: lerp(la.rect.x, lb.rect.x, k), y: lerp(la.rect.y, lb.rect.y, k),
                              w: lerp(la.rect.w, lb.rect.w, k), h: lerp(la.rect.h, lb.rect.h, k))
                l.opacity = lerp(la.opacity, lb.opacity, k)
            } else {
                l.opacity = lb.opacity * k
            }
            return l
        }
        for la in a.layers where !b.layers.contains(where: { $0.key == la.key }) {
            var l = la
            l.opacity = la.opacity * (1 - k)
            out.layers.append(l)
        }
        return out
    }
}

extension Frame {
    /// `a` dissolving into `b`: nothing moves.
    public static func crossfade(_ a: Frame, _ b: Frame, _ k: Double) -> Frame {
        var out = b
        let leaving = a.layers.map { la -> Placed in
            var l = la
            l.key += "~from"
            l.opacity = la.opacity * (1 - k)
            return l
        }
        out.layers = leaving + b.layers.map { lb in
            var l = lb
            l.opacity = lb.opacity * k
            return l
        }
        return out
    }
}

private func lerp(_ a: Double, _ b: Double, _ k: Double) -> Double { a + (b - a) * k }

/// Smootherstep: starts and ends at rest.
func easeInOut(_ x: Double) -> Double {
    let t = min(max(x, 0), 1)
    return t * t * t * (t * (t * 6 - 15) + 10)
}
