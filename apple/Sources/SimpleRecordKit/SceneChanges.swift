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

    /// Changes the look shown at recording time `s` to `new`.
    ///
    /// What isn't part of a scene (canvas, pointer, zoom, motion) belongs to
    /// the whole edit. The layout and the camera's size and place belong to
    /// the scene showing at `s`. Its style (background, frame, layers, the
    /// camera's outline and filters) changes in every scene that had the same.
    public mutating func setLook(_ new: Look, at s: Double) {
        let old = look(at: s)
        guard old.sceneDiffers(new) else {
            look = new.taking(sceneOf: look)
            return
        }
        let current = sceneChanges.lastIndex { $0.time <= s }
        // Every switch gets its whole scene, so each can be changed alone.
        let scenes = sceneChanges.map { look(at: $0.time) }

        func changed(_ l: Look, showing: Bool) -> Look {
            if showing { return l.taking(sceneOf: new) }
            var l = l
            if l.background == old.background { l.background = new.background }
            if l.device == old.device { l.device = new.device }
            if l.overlays == old.overlays { l.overlays = new.overlays }
            var (from, to) = (old.pip, new.pip)
            (from.size, from.share, from.place) = (l.pip.size, l.pip.share, l.pip.place)
            (to.size, to.share, to.place) = (l.pip.size, l.pip.share, l.pip.place)
            if l.pip == from { l.pip = to }
            return l
        }

        look = new.taking(sceneOf: changed(look, showing: current == nil))
        for i in sceneChanges.indices {
            let l = changed(scenes[i], showing: i == current)
            sceneChanges[i].scene = l.scene
            sceneChanges[i].pip = l.pip
            sceneChanges[i].look = l
        }
    }

    /// The switch being animated at `s` and how far along it is (0-1), with
    /// the look it starts from.
    func transition(at s: Double) -> (from: Look, progress: Double)? {
        guard let i = sceneChanges.lastIndex(where: { $0.time <= s }) else { return nil }
        let p = (s - sceneChanges[i].time) / max(look.transitionSeconds, 1e-3)
        // A switch that was cut out isn't seen starting: don't show its end.
        guard p < 1, keeps(sceneChanges[i].time) else { return nil }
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
        // From what was on screen, which may itself still be gliding.
        let since = sceneChanges.last { $0.time <= s }?.time ?? 0
        let from = frame(at: since - 1e-6, width: width, height: height)
        // A fade is for a new layout; moving the camera bubble still glides.
        if look.transition == .fade, t.from.layoutDiffers(look(at: s)) {
            return Frame.crossfade(from, to, easeInOut(t.progress))
        }
        return Frame.blend(from, to, easeInOut(t.progress))
    }
}

extension Frame {
    /// `a` gliding into `b`: layers with the same key move, resize and
    /// restyle, the rest fade out (under) or in. What can't be mixed (a
    /// shape, a picture) changes halfway.
    public static func blend(_ a: Frame, _ b: Frame, _ k: Double) -> Frame {
        let half = k < 0.5
        let leaving = a.layers.filter { la in !b.layers.contains { $0.key == la.key } }.map { la -> Placed in
            var l = la
            l.opacity = la.opacity * (1 - k)
            return l
        }
        let layers = b.layers.map { lb -> Placed in
            var l = lb
            guard let la = a.layers.first(where: { $0.key == lb.key }) else {
                l.opacity = lb.opacity * k
                return l
            }
            l.rect = .lerp(la.rect, lb.rect, k)
            l.opacity = lerp(la.opacity, lb.opacity, k)
            l.style = Style(shape: half ? la.style.shape : lb.style.shape,
                            roundness: lerp(la.style.roundness, lb.style.roundness, k),
                            border: lerp(la.style.border, lb.style.border, k),
                            borderColor: .lerp(la.style.borderColor, lb.style.borderColor, k),
                            shadow: lerp(la.style.shadow, lb.style.shadow, k))
            if half {
                l.fit = la.fit
                l.mirror = la.mirror
                l.effects = la.effects
            }
            return l
        }
        return Frame(background: .blend(a.background, b.background, k), layers: leaving + layers)
    }
}

extension Background {
    /// `a` turning into `b`: the colours and sizes mix, a picture changes
    /// halfway.
    static func blend(_ a: Background, _ b: Background, _ k: Double) -> Background {
        var out = b
        out.top = .lerp(a.top, b.top, k)
        out.bottom = .lerp(a.bottom, b.bottom, k)
        out.corner = lerp(a.corner, b.corner, k)
        out.shadow = lerp(a.shadow, b.shadow, k)
        out.inset = lerp(a.inset, b.inset, k)
        if k < 0.5 { out.imagePath = a.imagePath }
        out.blur = a.imagePath == b.imagePath ? lerp(a.blur, b.blur, k) : k < 0.5 ? a.blur : b.blur
        return out
    }
}

extension Frame {
    /// `a` dissolving into `b`: nothing moves.
    public static func crossfade(_ a: Frame, _ b: Frame, _ k: Double) -> Frame {
        var out = b
        out.background = .blend(a.background, b.background, k)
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
