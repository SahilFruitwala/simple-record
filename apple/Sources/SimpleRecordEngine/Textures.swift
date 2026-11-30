import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import SimpleRecordKit

/// A texture and its size.
public struct SourceTexture {
    public var texture: MTLTexture
    /// Premultiplied alpha (pictures); camera and screen frames are opaque.
    public var premultiplied: Bool

    public init(_ texture: MTLTexture, premultiplied: Bool = false) {
        self.texture = texture
        self.premultiplied = premultiplied
    }

    public var width: Int { texture.width }
    public var height: Int { texture.height }
    public var aspect: Double { Double(width) / Double(max(height, 1)) }
}

/// Where the compositor gets the picture for a layer's content. The live
/// preview, the editor and the export each hand it their own sources.
public protocol TextureProvider {
    func texture(for content: Content) -> SourceTexture?
    /// The background picture, if the look has one.
    var backgroundImage: SourceTexture? { get }
}

extension TextureProvider {
    public var backgroundImage: SourceTexture? { nil }
}

/// The pointer images a recording saw, as textures by index.
public final class CursorTextures: @unchecked Sendable {
    private let metal: MetalContext
    private let lock = NSLock()
    private var textures: [Int: MTLTexture] = [:]

    public init(metal: MetalContext = .shared) { self.metal = metal }

    /// Loads a project's pointer images.
    public convenience init(files: ProjectFiles, log: EventLog, metal: MetalContext = .shared) {
        self.init(metal: metal)
        for (i, c) in log.cursors.enumerated() {
            guard let src = CGImageSourceCreateWithURL(files.cursorImage(c) as CFURL, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
            add(img, at: i)
        }
    }

    public func add(_ image: CGImage, at index: Int) {
        guard let t = metal.texture(image) else { return }
        lock.lock(); textures[index] = t; lock.unlock()
    }

    public func texture(_ index: Int) -> MTLTexture? {
        lock.lock(); defer { lock.unlock() }
        return textures[index]
    }
}

/// The textures for one frame: the screen and camera frames wrapped for
/// Metal without copying, and the pointer images. Holds the wrappers until
/// it's released, so keep it alive until the GPU is done.
public final class FrameTextures: TextureProvider {
    private var screen: SourceTexture?
    private var camera: SourceTexture?
    private var videos: [String: SourceTexture] = [:]
    private let cursors: CursorTextures?
    public let backgroundImage: SourceTexture?
    private var keep: [CVMetalTexture] = []

    public init(metal: MetalContext, screen: CVPixelBuffer?, camera: CVPixelBuffer?, cursors: CursorTextures?,
                background: SourceTexture? = nil, videos: [String: CVPixelBuffer] = [:]) {
        self.cursors = cursors
        backgroundImage = background
        if let screen, let t = metal.texture(screen) { self.screen = SourceTexture(t.0); keep.append(t.1) }
        if let camera, let t = metal.texture(camera) { self.camera = SourceTexture(t.0); keep.append(t.1) }
        for (path, pb) in videos {
            if let t = metal.texture(pb) { self.videos[path] = SourceTexture(t.0); keep.append(t.1) }
        }
    }

    public func texture(for content: Content) -> SourceTexture? {
        switch content {
        case .screen: screen
        case .camera: camera
        case .cursor(let i): cursors?.texture(i).map { SourceTexture($0, premultiplied: true) }
        case .image, .text: OverlayTextures.shared.texture(for: content)
        case .video(let path): videos[path]
        case .feed(let key): videos[key]
        default: nil
        }
    }
}
