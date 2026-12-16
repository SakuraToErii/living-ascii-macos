import CoreGraphics
import Foundation
import Metal
import Darwin

// Screens may share immutable baked frames, while each player tracks its own drawables and decode position.
final class WallpaperLoop {
    let config: RenderConfig
    let frameSource: FrameLoopSource?
    let breeze: BreezeLayers?
    private let cacheKey: String
    private let storage: Storage

    private enum Storage: Equatable {
        case characters
        case memory(direct: Bool)
        case disk
    }

    var diskPath: String? { (frameSource as? CacheReader)?.path }
    var bytes: UInt64 { breeze?.allocatedBytes ?? frameSource?.totalStoredBytes ?? 0 }

    private init(config: RenderConfig, cacheKey: String, storage: Storage,
                 frameSource: FrameLoopSource? = nil, breeze: BreezeLayers? = nil) {
        self.config = config
        self.cacheKey = cacheKey
        self.storage = storage
        self.frameSource = frameSource
        self.breeze = breeze
    }

    static func prepare(
        configs: [RenderConfig], fallbackPaths: [String], style: GlyphStyle, zeroDiskMode: Bool,
        reusing previous: [WallpaperLoop], device: MTLDevice, library: MTLLibrary,
        commandQueue: MTLCommandQueue? = nil, sharedResources: MetalSharedResources? = nil,
        progress: @escaping (Double) -> Void, shouldCancel: @escaping () -> Bool
    ) throws -> [RenderConfig: WallpaperLoop] {
        let unique = Set(configs)
        let rawBytes = unique.reduce(UInt64(0)) {
            $0 + UInt64($1.cols * $1.rows * 8) * UInt64($1.frameCount)
        }
        // Keep the existing 2% RAM limit across all displays, including reused loops.
        let direct = rawBytes <= ProcessInfo.processInfo.physicalMemory / 50
        var protectedPaths = Set(previous.compactMap(\.diskPath))
        if !zeroDiskMode {
            for config in unique { protectedPaths.insert(CacheStore.cacheFileURL(for: config).path) }
        }
        var available: [RenderConfig: WallpaperLoop] = [:]
        for loop in previous { available[loop.config] = loop }
        var result: [RenderConfig: WallpaperLoop] = [:]
        var images: [String: CGImage] = [:]
        defer {
            images.removeAll()
            malloc_zone_pressure_relief(nil, 0)
        }
        var unreadable = Set<String>()
        let baker = MetalBaker(device: device, library: library, commandQueue: commandQueue, sharedResources: sharedResources)
        for requested in configs where result[requested] == nil {
            if shouldCancel() { throw BakerError.cancelled }
            let storage: Storage = requested.effect == .breeze && style == .chars
                ? .characters : (zeroDiskMode ? .memory(direct: direct) : .disk)
            let completed = Double(result.count)
            var paths = Set<String>()
            for path in [requested.imagePath] + fallbackPaths {
                guard !path.isEmpty, paths.insert(path).inserted, !unreadable.contains(path) else { continue }
                var config = requested
                config.imagePath = path
                // The existing disk key includes image size and modification time for in-place edits.
                let cacheKey = CacheStore.cacheFileURL(for: config).path
                if let loop = available[config], loop.storage == storage, loop.cacheKey == cacheKey {
                    result[requested] = loop
                    break
                }
                if storage == .disk {
                    protectedPaths.insert(cacheKey)
                    if let reader = try? CacheReader(path: cacheKey), reader.cols == config.cols,
                       reader.rows == config.rows, reader.frameCount == config.frameCount, reader.fps == config.fps {
                        CacheStore.touchCacheFile(at: cacheKey)
                        let loop = WallpaperLoop(config: config, cacheKey: cacheKey, storage: storage, frameSource: reader)
                        available[config] = loop
                        result[requested] = loop
                        break
                    }
                }
                guard let image = images[path] ?? MetalBaker.loadCGImage(at: path) else {
                    unreadable.insert(path)
                    continue
                }
                images[path] = image
                let loop = try autoreleasepool {
                    if shouldCancel() { throw BakerError.cancelled }
                    if storage == .characters {
                        let layers = try baker.bakeBreezeCharacters(image: image, config: config)
                        return WallpaperLoop(config: config, cacheKey: cacheKey, storage: storage, breeze: layers)
                    }
                    if storage == .disk { try CacheStore.ensureCacheDirectory() }
                    let baked = try baker.bake(
                        cgImage: image, config: config,
                        target: storage == .disk ? .disk(path: cacheKey) : .memory(preferZeroCopyRaw: direct),
                        keepingCachePaths: protectedPaths,
                        progress: { progress((completed + $0) / Double(unique.count)) },
                        shouldCancel: shouldCancel
                    )
                    let source: FrameLoopSource
                    if let loop = baked.memoryLoop {
                        source = loop
                    } else {
                        source = try CacheReader(path: cacheKey)
                    }
                    return WallpaperLoop(config: config, cacheKey: cacheKey, storage: storage, frameSource: source)
                }
                available[config] = loop
                result[requested] = loop
                break
            }
            guard result[requested] != nil else { throw BakerError.imageLoadFailed(requested.imagePath) }
            progress(Double(result.count) / Double(unique.count))
        }
        return result
    }
}
