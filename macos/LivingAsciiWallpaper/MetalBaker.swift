import Foundation
import Metal
import CoreGraphics
import ImageIO
import AppKit
import Darwin

enum BakerError: Error, LocalizedError {
    case cancelled
    case imageLoadFailed(String)
    case metalInitFailed(String)
    case pipelineFailed(String)
    case commandBufferFailed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "Bake cancelled"
        case .imageLoadFailed(let p): return "Failed to load image at \(p)"
        case .metalInitFailed(let m): return "Metal initialization failed: \(m)"
        case .pipelineFailed(let m): return "Metal pipeline creation failed: \(m)"
        case .commandBufferFailed(let m): return "Metal command buffer failed: \(m)"
        }
    }
}

enum BakeTarget {
    case memory(preferZeroCopyRaw: Bool = true)
    case disk(path: String)
}

// Two short, overlapping windows reject one-frame and two-frame excursions.
// Only the glyph byte (including polarity) is delayed. Motion and block colour
// retain their own samples at the centre frame.
final class GlyphStabilizer {
    private static let radii = [2, 3]
    static let delay = radii.reduce(0, +)
    private var windows: [[MmapBuffer<UInt8>]]
    private let output: MmapBuffer<UInt8>
    private var received = 0

    init(cellCount: Int) throws {
        func buffer() throws -> MmapBuffer<UInt8> {
            guard let frame = MmapBuffer<UInt8>(count: cellCount) else {
                throw BakerError.metalInitFailed("Glyph window")
            }
            return frame
        }
        windows = try Self.radii.map { radius in
            try (0..<(radius * 2 + 1)).map { _ in try buffer() }
        }
        output = try buffer()
    }

    // Feed five neighbours from each end so the same rule spans the loop seam.
    static func frames(_ count: Int) -> Range<Int> { -delay..<(count + delay) }

    static func phase(_ frame: Int, count: Int) -> Float {
        Float((frame % count + count) % count) / Float(count)
    }

    func push(_ bytes: UnsafePointer<UInt8>, stride: Int = 1) -> UnsafeBufferPointer<UInt8>? {
        received += 1
        var needed = 1
        for (pass, radius) in Self.radii.enumerated() {
            let next = windows[pass].removeFirst()
            if pass == 0 {
                if stride == 1 {
                    next.baseAddress.update(from: bytes, count: next.count)
                } else {
                    for i in 0..<next.count { next[i] = bytes[i * stride] }
                }
            } else {
                next.baseAddress.update(from: output.baseAddress, count: next.count)
            }
            windows[pass].append(next)
            needed += 2 * radius
            if received < needed { return nil }
            let window = windows[pass]
            let center = window[radius].baseAddress
            let left = window[radius - 1].baseAddress
            let right = window[radius + 1].baseAddress
            for i in 0..<next.count {
                let glyph = center[i]
                output[i] = glyph
                if left[i] == glyph && right[i] == glyph { continue }
                let before = radius - (left[i] == glyph ? 2 : 1)
                let after = radius + (right[i] == glyph ? 2 : 1)
                if after - before > radius { continue }
                let p = window[before][i]
                let n = window[after][i]
                if p == glyph || n == glyph { continue }
                if p == n || p == window[before - 1][i] {
                    output[i] = p
                } else if n == window[after + 1][i] {
                    output[i] = n
                }
            }
        }
        return UnsafeBufferPointer(start: output.baseAddress, count: output.count)
    }
}

// The serial write queue owns these buffers. A packed cell is two RGBA8 pixels,
// with its glyph code in the first alpha byte.
private final class PackedFrameWindow {
    private let stabilizer: GlyphStabilizer
    private var frames: [MmapBuffer<UInt8>]
    private let region: MTLRegion

    init(cols: Int, rows: Int) throws {
        region = MTLRegionMake2D(0, 0, cols * 2, rows)
        stabilizer = try GlyphStabilizer(cellCount: cols * rows)
        frames = try (0...GlyphStabilizer.delay).map { _ in
            guard let data = MmapBuffer<UInt8>(count: cols * rows * 8) else {
                throw BakerError.metalInitFailed("Packed frame window")
            }
            return data
        }
    }

    func append(_ texture: MTLTexture, frame: Int, to sink: BakeSink) throws -> Int? {
        let current = frames.removeFirst()
        texture.getBytes(current.baseAddress, bytesPerRow: region.size.width * 4, from: region, mipmapLevel: 0)
        frames.append(current)
        guard let glyphs = stabilizer.push(current.baseAddress + 3, stride: 8) else { return nil }
        let ready = frames[0].baseAddress
        for i in glyphs.indices { ready[i * 8 + 3] = glyphs[i] }
        let index = frame - GlyphStabilizer.delay
        try sink.writeFrame(index: index, rawBytes: ready)
        return index
    }
}

private enum BakeSink {
    case memory(InMemoryLoopBuilder)
    case disk(CacheWriter)

    static func make(target: BakeTarget, cols: Int, rows: Int, frameCount: Int, fps: Int) throws -> BakeSink {
        switch target {
        case .memory(let preferZeroCopyRaw):
            return .memory(InMemoryLoopBuilder(cols: cols, rows: rows, frameCount: frameCount, fps: fps, preferZeroCopyRaw: preferZeroCopyRaw))
        case .disk(let path):
            return .disk(try CacheWriter(finalPath: path, cols: cols, rows: rows, frameCount: frameCount, fps: fps))
        }
    }

    func writeFrame(index: Int, rawBytes: UnsafePointer<UInt8>) throws {
        switch self {
        case .memory(let builder):
            try builder.writeFrame(index: index, rawBytes: rawBytes)
        case .disk(let writer):
            try writer.writeFrame(index: index, rawBytes: rawBytes)
        }
    }

    func abortIfNeeded() {
        if case .disk(let writer) = self {
            writer.abortIfNeeded()
        }
    }

    func finish(keepingPaths: Set<String> = []) throws -> (cachePath: String, memoryLoop: InMemoryFrameLoop?, storedBytes: UInt64) {
        switch self {
        case .memory(let builder):
            let loop = builder.finish()
            return ("", loop, loop.totalStoredBytes)
        case .disk(let writer):
            let bytes = try writer.finish(keepingPaths: keepingPaths)
            return (writer.finalPath, nil, bytes)
        }
    }
}

struct BakeResult {
    let cachePath: String
    let memoryLoop: InMemoryFrameLoop?
    let cols: Int
    let rows: Int
    let frameCount: Int
    let fps: Int
    let totalStrands: Int
    let keptStrands: Int
    let bakeWallMs: Double
    let fileSizeBytes: UInt64
    let rawTotalBytes: UInt64
    let windDegrees: Double

    init(
        cachePath: String,
        memoryLoop: InMemoryFrameLoop? = nil,
        cols: Int,
        rows: Int,
        frameCount: Int,
        fps: Int,
        totalStrands: Int,
        keptStrands: Int,
        bakeWallMs: Double,
        fileSizeBytes: UInt64,
        rawTotalBytes: UInt64,
        windDegrees: Double
    ) {
        self.cachePath = cachePath
        self.memoryLoop = memoryLoop
        self.cols = cols
        self.rows = rows
        self.frameCount = frameCount
        self.fps = fps
        self.totalStrands = totalStrands
        self.keptStrands = keptStrands
        self.bakeWallMs = bakeWallMs
        self.fileSizeBytes = fileSizeBytes
        self.rawTotalBytes = rawTotalBytes
        self.windDegrees = windDegrees
    }
}

private struct BakeNoiseUniforms {
    var noiseSize: SIMD2<Float>
    var rqYMin: Float
    var rqYRange: Float
}

private struct BakeNormalUniforms {
    var mapSize: SIMD2<Float>
    var px: SIMD2<Float>
    var l0: SIMD4<Float>
}

private struct RelightUniforms {
    var sunDir: SIMD4<Float>
}

private struct FieldUniforms {
    var res: SIMD2<Float>
    var invRes: SIMD2<Float>
    var t: Float
    var amp: Float
    var lean: Float
    var rqYMin: Float
    var invRqYRange: Float
    var sunVOff: Float
    var pad0: Float = 0
    var pad1: Float = 0
    var halfVec: SIMD4<Float>
    var sheen: SIMD4<Float>
    var sunU: SIMD2<Float>
    var sunV: SIMD2<Float>
}

private struct AsciiReduceUniforms {
    var cols: UInt32
    var rows: UInt32
    var invRes: SIMD2<Float>
    var cell: SIMD2<Float>
    var scale: Float
    var sat: Float
    var glyphBoost: Float
    var highlightBoost: Float
}

private struct EffectReduceUniforms {
    var cols: UInt32
    var rows: UInt32
    var invRes: SIMD2<Float>
    var cell: SIMD2<Float>
    var scale: Float
    var t: Float
    var windRad: Float
    var lightRad: Float
    var aspect: Float
    var amp: Float
    var sat: Float
    var glyphBoost: Float
    var highlightBoost: Float
}

private struct Mulberry32 {
    var a: UInt32
    mutating func next() -> Double {
        a = a &+ 0x6d2b79f5
        var t = (a ^ (a >> 15)) &* (1 | a)
        t = (t &+ ((t ^ (t >> 7)) &* (61 | t))) ^ t
        return Double(t ^ (t >> 14)) / 4294967296.0
    }
}

private struct DerivedMaps {
    let texture: MTLTexture
    let data: [UInt8]
    let width: Int
    let height: Int
    let dominant: Double
    let tint: SIMD3<Float>
}

final class MetalBaker {
    private static let mapWidth = 640
    private static let maxBlurRadius = 42
    private static let histBins = 4096
    private static let segCount = 7
    private static let refW = 1080.0
    private static let refH = 1772.0
    private static let refStrands = 160000.0
    private static let noiseW = 1024
    private static let noiseH = 512

    private let device: MTLDevice
    private let library: MTLLibrary

    private let commandQueue: MTLCommandQueue?
    private let resources: MetalSharedResources

    init(device: MTLDevice, library: MTLLibrary, commandQueue: MTLCommandQueue? = nil,
         sharedResources: MetalSharedResources? = nil) {
        resources = sharedResources ?? MetalSharedResources(device: device, library: library)
        self.commandQueue = commandQueue ?? device.makeCommandQueue()
        self.device = device
        self.library = library
    }

    static func loadCGImage(at path: String) -> CGImage? {
        let url = URL(fileURLWithPath: path)
        let srcOpts: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return nil }
        guard let baseImg = CGImageSourceCreateImageAtIndex(source, 0, srcOpts as CFDictionary) else { return nil }

        // Respect EXIF orientation if present
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (props?[kCGImagePropertyOrientation] as? UInt32) ?? 1
        if orientation == 1 {
            return baseImg
        }

        let maxDim = max(baseImg.width, baseImg.height)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDim,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) ?? baseImg
    }

    private func purge(_ resources: MTLResource...) {
        for r in resources where r.storageMode != .memoryless {
            _ = r.setPurgeableState(.empty)
        }
    }

    func bake(
        cgImage: CGImage,
        config: RenderConfig,
        outputPath: String,
        keepingCachePaths: Set<String> = [],
        progress: ((Double) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> BakeResult {
        try bake(
            cgImage: cgImage,
            config: config,
            target: .disk(path: outputPath),
            keepingCachePaths: keepingCachePaths,
            progress: progress,
            shouldCancel: shouldCancel
        )
    }

    func bakeToMemory(
        cgImage: CGImage,
        config: RenderConfig,
        preferZeroCopyRaw: Bool = true,
        progress: ((Double) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> BakeResult {
        try bake(
            cgImage: cgImage,
            config: config,
            target: .memory(preferZeroCopyRaw: preferZeroCopyRaw),
            progress: progress,
            shouldCancel: shouldCancel
        )
    }

    func bake(
        cgImage: CGImage,
        config: RenderConfig,
        target: BakeTarget,
        keepingCachePaths: Set<String> = [],
        progress: ((Double) -> Void)? = nil,
        shouldCancel: (() -> Bool)? = nil
    ) throws -> BakeResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        return try autoreleasepool {
            guard let queue = commandQueue else {
                throw BakerError.metalInitFailed("makeCommandQueue failed")
            }

            let W = config.gridWidth
            let H = config.gridHeight
            let cols = config.cols
            let rows = config.rows
            let frameCount = config.frameCount

            if shouldCancel?() == true { throw BakerError.cancelled }

            // 1. Aspect-fill crop with focus = (0.5, 0.5)
            let cropped = try cropImage(cgImage, targetAspect: Double(W) / Double(H))

            // 2. Derive structure-tensor & height maps on GPU
            let maps = try autoreleasepool {
                try deriveMaps(from: cropped, queue: queue)
            }
            if shouldCancel?() == true { throw BakerError.cancelled }

            // 3. Upload cropped photo at W x H with mipmaps
            let photoTex = try autoreleasepool {
                try makePhotoTexture(from: cropped, width: W, height: H, queue: queue)
            }

            let windRad: Double = config.windDegrees.map { Double($0) * .pi / 180.0 } ?? maps.dominant
            let lightRad: Double = Double(config.lightDegrees) * .pi / 180.0
            let aspect = Double(W) / Double(H)

            if config.effect == .breeze {
                return try bakeBreezeEffect(
                    queue: queue,
                    maps: maps,
                    photoTex: photoTex,
                    config: config,
                    windRad: windRad,
                    lightRad: lightRad,
                    aspect: aspect,
                    target: target,
                    keepingCachePaths: keepingCachePaths,
                    startTime: startTime,
                    progress: progress,
                    shouldCancel: shouldCancel
                )
            }

            let windX = cos(windRad)
            let windY = sin(windRad)

            // Exact rq.y bounds over padded image corners (matching src/field.js)
            var rqYMin = Double.infinity
            var rqYMax = -Double.infinity
            for ux in [-0.08, 1.10] {
                for uy in [-0.06, 1.08] {
                    let rqy = -(ux * aspect) * windY + uy * windX
                    if rqy < rqYMin { rqYMin = rqy }
                    if rqy > rqYMax { rqYMax = rqy }
                }
            }
            let rqYRange = max(rqYMax - rqYMin, 1e-4)
            let invRqYRange = 1.0 / rqYRange

            // 4. Compile compute & render pipelines for bake
            let bakeNoisePSO = try makeComputePipeline("bakeNoiseKernel")
            let bakeNormalPSO = try makeComputePipeline("bakeNormalKernel")
            let relightPSO = try makeComputePipeline("relightKernel")
            let cullVisPSO = try makeComputePipeline("cullVisibilityKernel")
            let asciiReducePSO = try makeComputePipeline("asciiReducePackKernel")

            let colorStrandPSO = try makeRenderPipeline(
                vertex: "strandVertex", fragment: "strandColorFragment",
                colorFormat: .rgba16Float, depthFormat: .depth32Float, sampleCount: 4
            )
            let groundPSO = try makeRenderPipeline(
                vertex: "groundVertex", fragment: "groundFragment",
                colorFormat: .rgba16Float, depthFormat: .depth32Float, sampleCount: 4
            )
            let dirStrandPSO = try makeRenderPipeline(
                vertex: "strandVertex", fragment: "strandDirFragment",
                colorFormat: .rgba16Float, depthFormat: .depth32Float, sampleCount: 1
            )
            let idStrandPSO = try makeRenderPipeline(
                vertex: "strandIdVertex", fragment: "strandIdFragment",
                colorFormat: .r32Uint, depthFormat: .depth32Float, sampleCount: 1
            )

            let depthWriteDesc = MTLDepthStencilDescriptor()
            depthWriteDesc.depthCompareFunction = .less
            depthWriteDesc.isDepthWriteEnabled = true
            guard let depthWriteState = device.makeDepthStencilState(descriptor: depthWriteDesc) else {
                throw BakerError.pipelineFailed("depthWriteState")
            }

            let depthReadOnlyDesc = MTLDepthStencilDescriptor()
            depthReadOnlyDesc.depthCompareFunction = .less
            depthReadOnlyDesc.isDepthWriteEnabled = false
            guard let depthReadOnlyState = device.makeDepthStencilState(descriptor: depthReadOnlyDesc) else {
                throw BakerError.pipelineFailed("depthReadOnlyState")
            }

            // 5. Pre-bake periodic noise texture (1024x512 rgba16Float) and surface normals (640xmapH rgba16Float)
            let noiseTex = try makePrivateTex(width: Self.noiseW, height: Self.noiseH, format: .rgba16Float, usage: [.shaderWrite, .shaderRead])
            let normalTex = try makePrivateTex(width: maps.width, height: maps.height, format: .rgba16Float, usage: [.shaderWrite, .shaderRead])
            let relightTex = try makePrivateTex(width: maps.width, height: maps.height, format: .r16Float, usage: [.shaderWrite, .shaderRead])

            do {
                guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
                    throw BakerError.commandBufferFailed("precompute")
                }
                var noiseU = BakeNoiseUniforms(
                    noiseSize: SIMD2<Float>(Float(Self.noiseW), Float(Self.noiseH)),
                    rqYMin: Float(rqYMin),
                    rqYRange: Float(rqYRange)
                )
                enc.setComputePipelineState(bakeNoisePSO)
                enc.setTexture(noiseTex, index: 0)
                enc.setBytes(&noiseU, length: MemoryLayout<BakeNoiseUniforms>.stride, index: 0)
                dispatch2D(enc, pso: bakeNoisePSO, width: Self.noiseW, height: Self.noiseH)

                let l0Raw = SIMD3<Float>(Float(cos(lightRad)), Float(sin(lightRad)), 0.75)
                let l0Len = sqrt(l0Raw.x * l0Raw.x + l0Raw.y * l0Raw.y + l0Raw.z * l0Raw.z)
                let l0 = l0Raw / l0Len
                var normU = BakeNormalUniforms(
                    mapSize: SIMD2<Float>(Float(maps.width), Float(maps.height)),
                    px: SIMD2<Float>(5.0 / Float(W), 5.0 / Float(H)),
                    l0: SIMD4<Float>(l0.x, l0.y, l0.z, 0)
                )
                enc.setComputePipelineState(bakeNormalPSO)
                enc.setTexture(maps.texture, index: 0)
                enc.setTexture(normalTex, index: 1)
                enc.setBytes(&normU, length: MemoryLayout<BakeNormalUniforms>.stride, index: 0)
                dispatch2D(enc, pso: bakeNormalPSO, width: maps.width, height: maps.height)

                enc.endEncoding()
                cmd.commit()
                cmd.waitUntilCompleted()
                if let err = cmd.error { throw BakerError.commandBufferFailed(err.localizedDescription) }
            }

            if shouldCancel?() == true { throw BakerError.cancelled }

            // 6. Generate strand geometry (Mulberry32(640), front-to-back Z sort)
            var (baseVertBuf, indexBuf, geomBuf, staticBuf, rqBuf, totalStrands) = try buildStrandGeometry(
                width: W, height: H, density: Double(config.density), windRad: windRad, maps: maps
            )

            // Sun affine constants matching src/field.js
            let sunU = SIMD2<Float>(Float((0.65 * windX) / Double(H)), Float((0.65 * windY) / Double(H)))
            let sunV = SIMD2<Float>(Float((-windY * invRqYRange) / Double(H)), Float((windX * invRqYRange) / Double(H)))
            let sunVOff = Float(-rqYMin * invRqYRange)
            let sheen = SIMD4<Float>(maps.tint.x * 0.36, maps.tint.y * 0.36, maps.tint.z * 0.36, 0)

            var fieldU = FieldUniforms(
                res: SIMD2<Float>(Float(W), Float(H)),
                invRes: SIMD2<Float>(1.0 / Float(W), 1.0 / Float(H)),
                t: 0,
                amp: config.amp,
                lean: 0,
                rqYMin: Float(rqYMin),
                invRqYRange: Float(invRqYRange),
                sunVOff: sunVOff,
                halfVec: SIMD4<Float>(0, 0, 1, 0),
                sheen: sheen,
                sunU: sunU,
                sunV: sunV
            )

            let supportsMemoryless = device.supportsFamily(.apple4)
            let transientStorage: MTLStorageMode = supportsMemoryless ? .memoryless : .private

            // 7. 12-phase GPU visibility culling
            var keptStrands = totalStrands
            if totalStrands > 20000 {
                let culled = try autoreleasepool {
                    try cullOccludedStrands(
                        queue: queue,
                        idPSO: idStrandPSO,
                        cullPSO: cullVisPSO,
                        depthState: depthWriteState,
                        baseVertBuf: baseVertBuf,
                        indexBuf: indexBuf,
                        geomBuf: geomBuf,
                        staticBuf: staticBuf,
                        rqBuf: rqBuf,
                        noiseTex: noiseTex,
                        baseUniforms: fieldU,
                        count: totalStrands,
                        width: W,
                        height: H,
                        transientStorage: transientStorage
                    )
                }
                geomBuf = culled.geomBuf
                staticBuf = culled.staticBuf
                rqBuf = culled.rqBuf
                keptStrands = culled.keptCount
            }

            if shouldCancel?() == true { throw BakerError.cancelled }

            // 8. Allocate frame bake render targets (MSAA color & depths use .memoryless on Apple Silicon!)
            let colorMSAADesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: W, height: H, mipmapped: false)
            colorMSAADesc.textureType = .type2DMultisample
            colorMSAADesc.sampleCount = 4
            colorMSAADesc.storageMode = transientStorage
            colorMSAADesc.usage = [.renderTarget]
            guard let colorMSAATex = device.makeTexture(descriptor: colorMSAADesc) else {
                throw BakerError.metalInitFailed("colorMSAATex")
            }

            let depthMSAADesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: W, height: H, mipmapped: false)
            depthMSAADesc.textureType = .type2DMultisample
            depthMSAADesc.sampleCount = 4
            depthMSAADesc.storageMode = transientStorage
            depthMSAADesc.usage = [.renderTarget]
            guard let depthMSAATex = device.makeTexture(descriptor: depthMSAADesc) else {
                throw BakerError.metalInitFailed("depthMSAATex")
            }

            let colorResolvedTex = try makePrivateTex(width: W, height: H, format: .rgba16Float, usage: [.renderTarget, .shaderRead])
            let dirTex = try makePrivateTex(width: W, height: H, format: .rgba16Float, usage: [.renderTarget, .shaderRead])

            let dirDepthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: W, height: H, mipmapped: false)
            dirDepthDesc.storageMode = transientStorage
            dirDepthDesc.usage = [.renderTarget]
            guard let dirDepthTex = device.makeTexture(descriptor: dirDepthDesc) else {
                throw BakerError.metalInitFailed("dirDepthTex")
            }

            let packedDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: cols * 2, height: rows, mipmapped: false)
            packedDesc.storageMode = .shared
            packedDesc.usage = [.shaderWrite, .shaderRead]
            var packedTextures: [MTLTexture] = []
            packedTextures.reserveCapacity(2)
            for slot in 0..<2 {
                guard let tex = device.makeTexture(descriptor: packedDesc) else {
                    throw BakerError.metalInitFailed("packedTex[\(slot)]")
                }
                packedTextures.append(tex)
            }

            let templates = try glyphTemplates(scale: config.scale)
            // Always release all temporary bake GPU pages back to the OS kernel on completion or error
            defer {
                purge(
                    maps.texture, photoTex, noiseTex, normalTex, relightTex,
                    baseVertBuf, indexBuf, geomBuf, staticBuf, rqBuf,
                    colorResolvedTex, dirTex, packedTextures[0], packedTextures[1]
                )
            }

            var asciiU = AsciiReduceUniforms(
                cols: UInt32(cols),
                rows: UInt32(rows),
                invRes: SIMD2<Float>(1.0 / Float(W), 1.0 / Float(H)),
                cell: SIMD2<Float>(Float(config.cellW), Float(config.cellH)),
                scale: Float(config.scale),
                sat: 0.97,
                glyphBoost: 2.0,
                highlightBoost: 1.3
            )

            // 9. Stream frames into BakeSink (InMemoryLoopBuilder or CacheWriter v2) with 2-in-flight GPU/CPU pipelining
            let sink = try BakeSink.make(
                target: target,
                cols: cols,
                rows: rows,
                frameCount: frameCount,
                fps: config.fps
            )
            let pending = try PackedFrameWindow(cols: cols, rows: rows)
            let writeQueue = DispatchQueue(label: "com.livingascii.bake.write", qos: .utility)
            let slotSemaphore = DispatchSemaphore(value: 2)
            let writeGroup = DispatchGroup()
            let writeErrLock = NSLock()
            var writeError: Error? = nil

            defer { writeGroup.wait() }

            do {
                for frame in GlyphStabilizer.frames(frameCount) {
                    writeErrLock.lock()
                    let existingErr = writeError
                    writeErrLock.unlock()
                    if let existingErr {
                        throw existingErr
                    }
                    if shouldCancel?() == true {
                        throw BakerError.cancelled
                    }

                    slotSemaphore.wait()
                    let slot = frame & 1
                    let packedTex = packedTextures[slot]

                    // Re-check error/cancel after waiting on semaphore
                    writeErrLock.lock()
                    let postWaitErr = writeError
                    writeErrLock.unlock()
                    if let postWaitErr {
                        slotSemaphore.signal()
                        throw postWaitErr
                    }
                    if shouldCancel?() == true {
                        slotSemaphore.signal()
                        throw BakerError.cancelled
                    }

                    var submittedCmd: MTLCommandBuffer?
                    do {
                        try autoreleasepool {
                            let t = GlyphStabilizer.phase(frame, count: frameCount)
                            let tau: Float = 2.0 * .pi
                            fieldU.t = t
                            fieldU.lean = 0.3 * sin(tau * t)
                            let (sunDir, halfVec) = computeSunVectors(lightRad: lightRad, t: Double(t))
                            fieldU.halfVec = SIMD4<Float>(halfVec.x, halfVec.y, halfVec.z, 0)
                            var relightU = RelightUniforms(sunDir: SIMD4<Float>(sunDir.x, sunDir.y, sunDir.z, 0))

                            guard let cmd = queue.makeCommandBuffer() else {
                                throw BakerError.commandBufferFailed("frame \(frame)")
                            }

                            // Pass A: Relight LUT
                            if let enc = cmd.makeComputeCommandEncoder() {
                                enc.setComputePipelineState(relightPSO)
                                enc.setTexture(normalTex, index: 0)
                                enc.setTexture(relightTex, index: 1)
                                enc.setBytes(&relightU, length: MemoryLayout<RelightUniforms>.stride, index: 0)
                                dispatch2D(enc, pso: relightPSO, width: maps.width, height: maps.height)
                                enc.endEncoding()
                            }

                            // Pass B: 4x MSAA strands + ground (Early-Z)
                            let colorPass = MTLRenderPassDescriptor()
                            colorPass.colorAttachments[0].texture = colorMSAATex
                            colorPass.colorAttachments[0].resolveTexture = colorResolvedTex
                            colorPass.colorAttachments[0].loadAction = .clear
                            colorPass.colorAttachments[0].storeAction = .multisampleResolve
                            colorPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                            colorPass.depthAttachment.texture = depthMSAATex
                            colorPass.depthAttachment.loadAction = .clear
                            colorPass.depthAttachment.storeAction = .dontCare
                            colorPass.depthAttachment.clearDepth = 1.0

                            if let enc = cmd.makeRenderCommandEncoder(descriptor: colorPass) {
                                enc.setCullMode(.none)
                                enc.setDepthStencilState(depthWriteState)
                                enc.setRenderPipelineState(colorStrandPSO)
                                enc.setVertexBuffer(baseVertBuf, offset: 0, index: 0)
                                enc.setVertexBuffer(geomBuf, offset: 0, index: 1)
                                enc.setVertexBuffer(staticBuf, offset: 0, index: 2)
                                enc.setVertexBuffer(rqBuf, offset: 0, index: 3)
                                enc.setVertexBytes(&fieldU, length: MemoryLayout<FieldUniforms>.stride, index: 4)
                                enc.setVertexTexture(noiseTex, index: 0)
                                enc.setFragmentBytes(&fieldU, length: MemoryLayout<FieldUniforms>.stride, index: 0)
                                enc.setFragmentTexture(photoTex, index: 0)
                                enc.setFragmentTexture(relightTex, index: 1)
                                enc.setFragmentTexture(noiseTex, index: 2)
                                enc.drawIndexedPrimitives(
                                    type: .triangle,
                                    indexCount: Self.segCount * 6,
                                    indexType: .uint16,
                                    indexBuffer: indexBuf,
                                    indexBufferOffset: 0,
                                    instanceCount: keptStrands
                                )

                                // Ground pass at z = 0.999 with depth read-only
                                enc.setDepthStencilState(depthReadOnlyState)
                                enc.setRenderPipelineState(groundPSO)
                                enc.setFragmentBytes(&fieldU, length: MemoryLayout<FieldUniforms>.stride, index: 0)
                                enc.setFragmentTexture(photoTex, index: 0)
                                enc.setFragmentTexture(noiseTex, index: 1)
                                enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                                enc.endEncoding()
                            }

                            // Pass C: 1x Direction pass
                            let dirPass = MTLRenderPassDescriptor()
                            dirPass.colorAttachments[0].texture = dirTex
                            dirPass.colorAttachments[0].loadAction = .clear
                            dirPass.colorAttachments[0].storeAction = .store
                            dirPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                            dirPass.depthAttachment.texture = dirDepthTex
                            dirPass.depthAttachment.loadAction = .clear
                            dirPass.depthAttachment.storeAction = .dontCare
                            dirPass.depthAttachment.clearDepth = 1.0

                            if let enc = cmd.makeRenderCommandEncoder(descriptor: dirPass) {
                                enc.setCullMode(.none)
                                enc.setDepthStencilState(depthWriteState)
                                enc.setRenderPipelineState(dirStrandPSO)
                                enc.setVertexBuffer(baseVertBuf, offset: 0, index: 0)
                                enc.setVertexBuffer(geomBuf, offset: 0, index: 1)
                                enc.setVertexBuffer(staticBuf, offset: 0, index: 2)
                                enc.setVertexBuffer(rqBuf, offset: 0, index: 3)
                                enc.setVertexBytes(&fieldU, length: MemoryLayout<FieldUniforms>.stride, index: 4)
                                enc.setVertexTexture(noiseTex, index: 0)
                                enc.drawIndexedPrimitives(
                                    type: .triangle,
                                    indexCount: Self.segCount * 6,
                                    indexType: .uint16,
                                    indexBuffer: indexBuf,
                                    indexBufferOffset: 0,
                                    instanceCount: keptStrands
                                )
                                enc.endEncoding()
                            }

                            // Pass D: Single-pass ASCII reduction & packing compute kernel
                            if let enc = cmd.makeComputeCommandEncoder() {
                                enc.setComputePipelineState(asciiReducePSO)
                                enc.setTexture(colorResolvedTex, index: 0)
                                enc.setTexture(dirTex, index: 1)
                                enc.setTexture(packedTex, index: 2)
                                enc.setBytes(&asciiU, length: MemoryLayout<AsciiReduceUniforms>.stride, index: 0)
                                templates.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 4) }
                                dispatch2D(enc, pso: asciiReducePSO, width: cols, height: rows)
                                enc.endEncoding()
                            }

                            cmd.commit()
                            submittedCmd = cmd
                        }
                    } catch {
                        slotSemaphore.signal()
                        throw error
                    }

                    guard let cmd = submittedCmd else {
                        slotSemaphore.signal()
                        throw BakerError.commandBufferFailed("frame \(frame)")
                    }

                    // Overlap GPU rendering of frame+1 with serial CPU readback + LZ4 + disk write of frame
                    writeGroup.enter()
                    writeQueue.async {
                        defer {
                            slotSemaphore.signal()
                            writeGroup.leave()
                        }
                        cmd.waitUntilCompleted()

                        writeErrLock.lock()
                        let alreadyFailed = (writeError != nil)
                        writeErrLock.unlock()
                        if alreadyFailed || shouldCancel?() == true { return }

                        if let err = cmd.error {
                            writeErrLock.lock()
                            if writeError == nil {
                                writeError = BakerError.commandBufferFailed(err.localizedDescription)
                            }
                            writeErrLock.unlock()
                            return
                        }

                        do {
                            if let index = try pending.append(packedTex, frame: frame, to: sink) {
                                progress?(Double(index + 1) / Double(frameCount))
                            }
                        } catch {
                            writeErrLock.lock()
                            if writeError == nil { writeError = error }
                            writeErrLock.unlock()
                        }
                    }
                }

                // Wait for all in-flight GPU renders & serial encodes before finalizing
                writeGroup.wait()

                writeErrLock.lock()
                let finalWriteErr = writeError
                writeErrLock.unlock()
                if let finalWriteErr {
                    throw finalWriteErr
                }
                if shouldCancel?() == true {
                    throw BakerError.cancelled
                }
            } catch {
                writeGroup.wait()
                sink.abortIfNeeded()
                throw error
            }

            let finished = try sink.finish(keepingPaths: keepingCachePaths)

            let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
            let rawTotal = UInt64(cols * rows * 8) * UInt64(frameCount)

            return BakeResult(
                cachePath: finished.cachePath,
                memoryLoop: finished.memoryLoop,
                cols: cols,
                rows: rows,
                frameCount: frameCount,
                fps: config.fps,
                totalStrands: totalStrands,
                keptStrands: keptStrands,
                bakeWallMs: elapsedMs,
                fileSizeBytes: finished.storedBytes,
                rawTotalBytes: rawTotal,
                windDegrees: windRad * 180.0 / .pi
            )
        }
    }

    // MARK: - Static-Image Seamless Looping Effect Bake (breeze)

    private func bakeBreezeEffect(
        queue: MTLCommandQueue,
        maps: DerivedMaps,
        photoTex: MTLTexture,
        config: RenderConfig,
        windRad: Double,
        lightRad: Double,
        aspect: Double,
        target: BakeTarget,
        keepingCachePaths: Set<String>,
        startTime: CFAbsoluteTime,
        progress: ((Double) -> Void)?,
        shouldCancel: (() -> Bool)?
    ) throws -> BakeResult {
        let W = config.gridWidth
        let H = config.gridHeight
        let cols = config.cols
        let rows = config.rows
        let frameCount = config.frameCount

        var packedTextures: [MTLTexture] = []

        defer {
            purge(maps.texture, photoTex)
            for tex in packedTextures { purge(tex) }
        }

        if shouldCancel?() == true { throw BakerError.cancelled }

        let effectPSO = try makeComputePipeline("breezeReducePackKernel")

        if shouldCancel?() == true { throw BakerError.cancelled }

        let packedDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: cols * 2, height: rows, mipmapped: false)
        packedDesc.storageMode = .shared
        packedDesc.usage = [.shaderWrite, .shaderRead]
        packedTextures.reserveCapacity(2)
        for slot in 0..<2 {
            guard let tex = device.makeTexture(descriptor: packedDesc) else {
                throw BakerError.metalInitFailed("packedTex[\(slot)]")
            }
            packedTextures.append(tex)
        }

        let templates = try glyphTemplates(scale: config.scale)
        var effectU = EffectReduceUniforms(
            cols: UInt32(cols),
            rows: UInt32(rows),
            invRes: SIMD2<Float>(1.0 / Float(W), 1.0 / Float(H)),
            cell: SIMD2<Float>(Float(config.cellW), Float(config.cellH)),
            scale: Float(config.scale),
            t: 0,
            windRad: Float(windRad),
            lightRad: Float(lightRad),
            aspect: Float(aspect),
            amp: config.amp,
            sat: 0.97,
            glyphBoost: 2.0,
            highlightBoost: 1.3
        )

        let sink = try BakeSink.make(
            target: target,
            cols: cols,
            rows: rows,
            frameCount: frameCount,
            fps: config.fps
        )
        let pending = try PackedFrameWindow(cols: cols, rows: rows)
        let writeQueue = DispatchQueue(label: "com.livingascii.bake.write", qos: .utility)
        let slotSemaphore = DispatchSemaphore(value: 2)
        let writeGroup = DispatchGroup()
        let writeErrLock = NSLock()
        var writeError: Error? = nil

        defer { writeGroup.wait() }

        do {
            for frame in GlyphStabilizer.frames(frameCount) {
                writeErrLock.lock()
                let existingErr = writeError
                writeErrLock.unlock()
                if let existingErr {
                    throw existingErr
                }
                if shouldCancel?() == true {
                    throw BakerError.cancelled
                }

                slotSemaphore.wait()
                let slot = frame & 1
                let packedTex = packedTextures[slot]

                writeErrLock.lock()
                let postWaitErr = writeError
                writeErrLock.unlock()
                if let postWaitErr {
                    slotSemaphore.signal()
                    throw postWaitErr
                }
                if shouldCancel?() == true {
                    slotSemaphore.signal()
                    throw BakerError.cancelled
                }

                var submittedCmd: MTLCommandBuffer?
                do {
                    try autoreleasepool {
                        let tNorm = GlyphStabilizer.phase(frame, count: frameCount)
                        guard let cmd = queue.makeCommandBuffer(),
                              let enc = cmd.makeComputeCommandEncoder()
                        else {
                            throw BakerError.commandBufferFailed("frame \(frame)")
                        }
                        enc.setComputePipelineState(effectPSO)
                        enc.setTexture(photoTex, index: 0)
                        enc.setTexture(maps.texture, index: 1)
                        effectU.t = tNorm
                        enc.setTexture(packedTex, index: 2)
                        enc.setBytes(&effectU, length: MemoryLayout<EffectReduceUniforms>.stride, index: 0)
                        templates.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 4) }
                        dispatch2D(enc, pso: effectPSO, width: cols, height: rows)
                        enc.endEncoding()
                        cmd.commit()
                        submittedCmd = cmd
                    }
                } catch {
                    slotSemaphore.signal()
                    throw error
                }

                guard let cmd = submittedCmd else {
                    slotSemaphore.signal()
                    throw BakerError.commandBufferFailed("frame \(frame)")
                }

                writeGroup.enter()
                writeQueue.async {
                    defer {
                        slotSemaphore.signal()
                        writeGroup.leave()
                    }
                    cmd.waitUntilCompleted()

                    writeErrLock.lock()
                    let alreadyFailed = (writeError != nil)
                    writeErrLock.unlock()
                    if alreadyFailed || shouldCancel?() == true { return }

                    if let err = cmd.error {
                        writeErrLock.lock()
                        if writeError == nil {
                            writeError = BakerError.commandBufferFailed(err.localizedDescription)
                        }
                        writeErrLock.unlock()
                        return
                    }

                    do {
                        if let index = try pending.append(packedTex, frame: frame, to: sink) {
                            progress?(Double(index + 1) / Double(frameCount))
                        }
                    } catch {
                        writeErrLock.lock()
                        if writeError == nil { writeError = error }
                        writeErrLock.unlock()
                    }
                }
            }

            writeGroup.wait()

            writeErrLock.lock()
            let finalWriteErr = writeError
            writeErrLock.unlock()
            if let finalWriteErr {
                throw finalWriteErr
            }
            if shouldCancel?() == true {
                throw BakerError.cancelled
            }
        } catch {
            writeGroup.wait()
            sink.abortIfNeeded()
            throw error
        }

        let finished = try sink.finish(keepingPaths: keepingCachePaths)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
        let rawTotal = UInt64(cols * rows * 8) * UInt64(frameCount)

        return BakeResult(
            cachePath: finished.cachePath,
            memoryLoop: finished.memoryLoop,
            cols: cols,
            rows: rows,
            frameCount: frameCount,
            fps: config.fps,
            totalStrands: 0,
            keptStrands: 0,
            bakeWallMs: elapsedMs,
            fileSizeBytes: finished.storedBytes,
            rawTotalBytes: rawTotal,
            windDegrees: windRad * 180.0 / .pi
        )
    }

    // MARK: - Image Cropping & Upload

    private func cropImage(_ image: CGImage, targetAspect: Double) throws -> CGImage {
        let iw = Double(image.width)
        let ih = Double(image.height)
        var cw = iw
        var ch = ih
        if iw / ih > targetAspect {
            cw = (ih * targetAspect).rounded()
        } else {
            ch = (iw / targetAspect).rounded()
        }
        let cropW = max(1, min(image.width, Int(cw)))
        let cropH = max(1, min(image.height, Int(ch)))
        let x = Int(((iw - Double(cropW)) * 0.5).rounded())
        let y = Int(((ih - Double(cropH)) * 0.5).rounded())
        let rect = CGRect(x: x, y: y, width: cropW, height: cropH)
        return image.cropping(to: rect) ?? image
    }

    private func renderCGImageToRGBA8(_ image: CGImage, width: Int, height: Int, rowBytes: Int) throws -> MmapBuffer<UInt8> {
        guard let buf = MmapBuffer<UInt8>(count: rowBytes * height) else {
            throw BakerError.imageLoadFailed("MmapBuffer allocation failed")
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: buf.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: rowBytes,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw BakerError.imageLoadFailed("CGContext creation failed")
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buf
    }

    private func makePhotoTexture(from image: CGImage, width: Int, height: Int, queue: MTLCommandQueue) throws -> MTLTexture {
        let alignment = max(16, device.minimumLinearTextureAlignment(for: .rgba8Unorm))
        let rowBytes = (width * 4 + alignment - 1) / alignment * alignment
        let bytes = try renderCGImageToRGBA8(image, width: width, height: height, rowBytes: rowBytes)
        guard let staging = device.makeBuffer(bytesNoCopy: bytes.baseAddress, length: bytes.byteLength,
                                              options: .storageModeShared, deallocator: nil) else {
            throw BakerError.metalInitFailed("photo staging buffer")
        }

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: true)
        dstDesc.storageMode = .private
        dstDesc.usage = [.shaderRead]
        guard let dst = device.makeTexture(descriptor: dstDesc) else {
            throw BakerError.metalInitFailed("photo private texture")
        }

        guard let cmd = queue.makeCommandBuffer(), let blit = cmd.makeBlitCommandEncoder() else {
            throw BakerError.commandBufferFailed("photo upload")
        }
        blit.copy(
            from: staging, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: rowBytes * height,
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: dst, destinationSlice: 0, destinationLevel: 0,
            destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.generateMipmaps(for: dst)
        blit.endEncoding()
        cmd.commit()
        withExtendedLifetime(bytes) { cmd.waitUntilCompleted() }
        if let err = cmd.error { throw BakerError.commandBufferFailed(err.localizedDescription) }
        return dst
    }

    // MARK: - Map Derivation (src/maps.js)

    private func deriveMaps(from image: CGImage, queue: MTLCommandQueue) throws -> DerivedMaps {
        let w = Self.mapWidth
        let h = max(2, Int((Double(Self.mapWidth) * Double(image.height) / Double(image.width)).rounded()))
        let srcBytes = try renderCGImageToRGBA8(image, width: w, height: h, rowBytes: w * 4)

        // Compute linear image tint directly from small 640 x h buffer
        var tintAcc = SIMD3<Double>(0, 0, 0)
        let count = w * h
        let srcPtr = srcBytes.baseAddress
        for i in 0..<count {
            let o = i * 4
            tintAcc.x += pow(Double(srcPtr[o]) / 255.0, 2.2)
            tintAcc.y += pow(Double(srcPtr[o + 1]) / 255.0, 2.2)
            tintAcc.z += pow(Double(srcPtr[o + 2]) / 255.0, 2.2)
        }
        let tmax = max(tintAcc.x, max(tintAcc.y, max(tintAcc.z, 1e-6)))
        let tint = SIMD3<Float>(Float(tintAcc.x / tmax), Float(tintAcc.y / tmax), Float(tintAcc.z / tmax))

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        srcDesc.storageMode = .shared
        srcDesc.usage = [.shaderRead]
        guard let srcTex = device.makeTexture(descriptor: srcDesc) else {
            throw BakerError.metalInitFailed("map srcTex")
        }
        srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: srcPtr, bytesPerRow: w * 4)

        let lumaTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let tmpTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let ridgeTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let clumpTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let fineTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let gradTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])
        let tensorTex = try makePrivateTex(width: w, height: h, format: .rgba32Float, usage: [.shaderRead, .shaderWrite])

        let packDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        packDesc.storageMode = .shared
        packDesc.usage = [.shaderWrite, .shaderRead]
        guard let packTex = device.makeTexture(descriptor: packDesc) else {
            throw BakerError.metalInitFailed("map packTex")
        }

        let lumaPSO = try makeComputePipeline("lumaKernel")
        let blurPSO = try makeComputePipeline("blur1DKernel")
        let gradPSO = try makeComputePipeline("gradKernel")
        let packPSO = try makeComputePipeline("packMapsKernel")

        guard let cmd = queue.makeCommandBuffer(), let enc = cmd.makeComputeCommandEncoder() else {
            throw BakerError.commandBufferFailed("deriveMaps")
        }

        // Luma
        enc.setComputePipelineState(lumaPSO)
        enc.setTexture(srcTex, index: 0)
        enc.setTexture(lumaTex, index: 1)
        dispatch2D(enc, pso: lumaPSO, width: w, height: h)

        func encodeBlur(src: MTLTexture, dst: MTLTexture, sigma: Double) {
            let (radius, weights) = gaussianHalfKernel(sigma: sigma)
            // Pack BlurUniforms (208 bytes): int2 size, int2 axis, int radius, 3x pad, float[44] weights
            var buf = [UInt8](repeating: 0, count: 208)
            func writeInt32(_ val: Int32, at byteOffset: Int) {
                var v = val
                withUnsafeBytes(of: &v) { src in
                    buf.replaceSubrange(byteOffset..<(byteOffset + 4), with: src)
                }
            }
            writeInt32(Int32(w), at: 0)
            writeInt32(Int32(h), at: 4)
            writeInt32(1, at: 8)
            writeInt32(0, at: 12)
            writeInt32(Int32(radius), at: 16)
            for i in 0..<weights.count {
                var f = weights[i]
                withUnsafeBytes(of: &f) { src in
                    buf.replaceSubrange((32 + i * 4)..<(36 + i * 4), with: src)
                }
            }

            enc.setComputePipelineState(blurPSO)
            enc.setTexture(src, index: 0)
            enc.setTexture(tmpTex, index: 1)
            enc.setBytes(buf, length: buf.count, index: 0)
            dispatch2D(enc, pso: blurPSO, width: w, height: h)

            // Vertical axis = (0, 1)
            writeInt32(0, at: 8)
            writeInt32(1, at: 12)
            enc.setTexture(tmpTex, index: 0)
            enc.setTexture(dst, index: 1)
            enc.setBytes(buf, length: buf.count, index: 0)
            dispatch2D(enc, pso: blurPSO, width: w, height: h)
        }

        encodeBlur(src: lumaTex, dst: ridgeTex, sigma: 14.0)
        encodeBlur(src: lumaTex, dst: clumpTex, sigma: 3.5)
        encodeBlur(src: lumaTex, dst: fineTex, sigma: 1.0)

        enc.setComputePipelineState(gradPSO)
        enc.setTexture(fineTex, index: 0)
        enc.setTexture(gradTex, index: 1)
        dispatch2D(enc, pso: gradPSO, width: w, height: h)

        encodeBlur(src: gradTex, dst: tensorTex, sigma: 4.0)

        enc.setComputePipelineState(packPSO)
        enc.setTexture(ridgeTex, index: 0)
        enc.setTexture(clumpTex, index: 1)
        enc.setTexture(tensorTex, index: 2)
        enc.setTexture(packTex, index: 3)
        dispatch2D(enc, pso: packPSO, width: w, height: h)

        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        if let err = cmd.error { throw BakerError.commandBufferFailed(err.localizedDescription) }

        guard let packedBuf = MmapBuffer<Float>(count: count * 4) else {
            throw BakerError.metalInitFailed("packedBuf")
        }
        packTex.getBytes(packedBuf.baseAddress, bytesPerRow: w * 4 * MemoryLayout<Float>.stride, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        purge(srcTex, lumaTex, tmpTex, ridgeTex, clumpTex, fineTex, gradTex, tensorTex, packTex)

        let packedPtr = packedBuf.baseAddress
        let (ridgeLo, ridgeSpan) = quantileBounds(packedPtr, stride: 4, offset: 0, count: count)
        let (clumpLo, clumpSpan) = quantileBounds(packedPtr, stride: 4, offset: 1, count: count)

        var mapData = [UInt8](repeating: 0, count: count * 4)
        var sx = 0.0
        var sy = 0.0
        for i in 0..<count {
            let o = i * 4
            let vx = Double(packedPtr[o + 2])
            let vy = Double(packedPtr[o + 3])
            sx += vx
            sy += vy
            let r = min(1.0, max(0.0, (Double(packedPtr[o]) - ridgeLo) / ridgeSpan))
            let c = min(1.0, max(0.0, (Double(packedPtr[o + 1]) - clumpLo) / clumpSpan))
            mapData[o] = UInt8(min(255.0, max(0.0, r * 255.0)))
            mapData[o + 1] = UInt8(min(255.0, max(0.0, c * 255.0)))
            mapData[o + 2] = UInt8(min(255.0, max(0.0, (0.5 + 0.5 * vx) * 255.0)))
            mapData[o + 3] = UInt8(min(255.0, max(0.0, (0.5 + 0.5 * vy) * 255.0)))
        }

        let mapDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
        mapDesc.storageMode = .shared
        mapDesc.usage = [.shaderRead]
        guard let mapTex = device.makeTexture(descriptor: mapDesc) else {
            throw BakerError.metalInitFailed("mapTex")
        }
        mapTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: mapData, bytesPerRow: w * 4)

        var dominant = 0.5 * atan2(sy, sx)
        if abs(cos(dominant)) < 0.2 { dominant = .pi / 2.0 }

        return DerivedMaps(texture: mapTex, data: mapData, width: w, height: h, dominant: dominant, tint: tint)
    }

    private func gaussianHalfKernel(sigma: Double) -> (Int, [Float]) {
        let radius = min(Self.maxBlurRadius, Int(ceil(sigma * 3.0)))
        var weights = [Float](repeating: 0, count: Self.maxBlurRadius + 1)
        var sum = 1.0
        weights[0] = 1.0
        for i in 1...radius {
            let w = exp(-(Double(i * i)) / (2.0 * sigma * sigma))
            weights[i] = Float(w)
            sum += 2.0 * w
        }
        let invSum = Float(1.0 / sum)
        for i in 0...radius { weights[i] *= invSum }
        return (radius, weights)
    }

    private func quantileBounds(_ values: UnsafePointer<Float>, stride: Int, offset: Int, count: Int) -> (Double, Double) {
        var loMin = Double.infinity
        var hiMax = -Double.infinity
        for i in 0..<count {
            let v = Double(values[i * stride + offset])
            if v < loMin { loMin = v }
            if v > hiMax { hiMax = v }
        }
        let span = max(hiMax - loMin, 1e-6)
        var hist = [UInt32](repeating: 0, count: Self.histBins)
        let scale = Double(Self.histBins - 1) / span
        for i in 0..<count {
            let v = Double(values[i * stride + offset])
            let bin = min(Self.histBins - 1, max(0, Int((v - loMin) * scale)))
            hist[bin] &+= 1
        }
        let loTarget = Int(Double(count) * 0.01)
        let hiTarget = Int(Double(count) * 0.99)
        var acc = 0
        var lo = loMin
        var hi = hiMax
        var foundLo = false
        for b in 0..<Self.histBins {
            acc += Int(hist[b])
            if !foundLo && acc > loTarget {
                lo = loMin + ((Double(b) + 0.5) / Double(Self.histBins)) * span
                foundLo = true
            }
            if acc > hiTarget {
                hi = loMin + ((Double(b) + 0.5) / Double(Self.histBins)) * span
                break
            }
        }
        return (lo, max(hi - lo, 1e-6))
    }

    // MARK: - Strand Geometry & GPU Visibility Cull (src/field.js)

    private func smoothstep(_ e0: Double, _ e1: Double, _ x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - e0) / (e1 - e0)))
        return t * t * (3.0 - 2.0 * t)
    }

    private func sampleMapBilinear(_ data: [UInt8], mw: Int, mh: Int, u: Double, vTopDown: Double) -> (Double, Double, Double) {
        let fx = min(Double(mw - 1), max(0.0, u * Double(mw) - 0.5))
        let fy = min(Double(mh - 1), max(0.0, vTopDown * Double(mh) - 0.5))
        let x0 = Int(floor(fx))
        let y0 = Int(floor(fy))
        let x1 = min(mw - 1, x0 + 1)
        let y1 = min(mh - 1, y0 + 1)
        let tx = fx - Double(x0)
        let ty = fy - Double(y0)
        let i00 = (y0 * mw + x0) * 4
        let i10 = (y0 * mw + x1) * 4
        let i01 = (y1 * mw + x0) * 4
        let i11 = (y1 * mw + x1) * 4
        let w00 = (1.0 - tx) * (1.0 - ty)
        let w10 = tx * (1.0 - ty)
        let w01 = (1.0 - tx) * ty
        let w11 = tx * ty
        let inv = 1.0 / 255.0
        let mg = (Double(data[i00 + 1]) * w00 + Double(data[i10 + 1]) * w10 + Double(data[i01 + 1]) * w01 + Double(data[i11 + 1]) * w11) * inv
        let mb = (Double(data[i00 + 2]) * w00 + Double(data[i10 + 2]) * w10 + Double(data[i01 + 2]) * w01 + Double(data[i11 + 2]) * w11) * inv
        let ma = (Double(data[i00 + 3]) * w00 + Double(data[i10 + 3]) * w10 + Double(data[i01 + 3]) * w01 + Double(data[i11 + 3]) * w11) * inv
        return (mg, mb, ma)
    }

    private func buildStrandGeometry(
        width W: Int,
        height H: Int,
        density: Double,
        windRad: Double,
        maps: DerivedMaps
    ) throws -> (MTLBuffer, MTLBuffer, MTLBuffer, MTLBuffer, MTLBuffer, Int) {
        let wf = Double(W)
        let hf = Double(H)
        let count = max(1, Int((Self.refStrands * density * (wf * hf) / (Self.refW * Self.refH)).rounded()))
        let scale = sqrt((wf * hf) / (Self.refW * Self.refH))
        let tau = 2.0 * Double.pi

        var baseVerts: [SIMD2<Float>] = []
        baseVerts.reserveCapacity((Self.segCount + 1) * 2)
        for i in 0...Self.segCount {
            baseVerts.append(SIMD2<Float>(-1, Float(i)))
            baseVerts.append(SIMD2<Float>(1, Float(i)))
        }
        var indices: [UInt16] = []
        indices.reserveCapacity(Self.segCount * 6)
        for i in 0..<Self.segCount {
            let a = UInt16(i * 2)
            indices.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2])
        }

        let windX = cos(windRad)
        let windY = sin(windRad)
        let aspect = wf / hf
        let cols = Int(ceil(sqrt(Double(count) * aspect)))
        let rows = Int(ceil(Double(count) / Double(cols)))
        let invSqrtDens = 1.0 / sqrt(density)

        var rand = Mulberry32(a: 640)
        guard let rawGeom = MmapBuffer<SIMD4<Float>>(count: count),
              let rawStatic = MmapBuffer<SIMD4<Float>>(count: count),
              let rawRq = MmapBuffer<SIMD2<Float>>(count: count),
              let zVals = MmapBuffer<Float>(count: count),
              let order = MmapBuffer<Int32>(count: count)
        else {
            throw BakerError.metalInitFailed("strand staging mmap")
        }

        let gRaw = rawGeom.baseAddress
        let sRaw = rawStatic.baseAddress
        let rRaw = rawRq.baseAddress
        let zRaw = zVals.baseAddress
        let oRaw = order.baseAddress

        for i in 0..<count {
            let cx = i % cols
            let cy = (i / cols) % rows
            let rx = -0.04 + ((Double(cx) + rand.next()) / Double(cols)) * 1.06
            let ry = -0.03 + ((Double(cy) + rand.next()) / Double(rows)) * 1.05
            let lenParam = (48.0 + 62.0 * rand.next()) * scale
            let widParam = (3.0 + 2.4 * rand.next()) * scale * invSqrtDens
            let ownPhase = rand.next() * tau
            let curl = (rand.next() - 0.5) * 0.6
            let depth = rand.next()

            // Convert Y-up ry to top-down Metal map V = 1.0 - ry
            let (mg, mb, ma) = sampleMapBilinear(maps.data, mw: maps.width, mh: maps.height, u: rx, vTopDown: 1.0 - ry)
            let svx = mb * 2.0 - 1.0
            let svy = ma * 2.0 - 1.0
            let svLen = hypot(svx, svy)
            var combed = windRad
            if svLen > 1e-4 {
                let th = 0.5 * atan2(svy, svx)
                var dx = cos(th)
                var dy = sin(th)
                if dx * windX + dy * windY < 0 {
                    dx = -dx
                    dy = -dy
                }
                combed = atan2(dy, dx)
            }
            let phFrac = ownPhase * 0.731 - floor(ownPhase * 0.731)
            let scattered = windRad + (phFrac - 0.5) * 0.9
            let blend = smoothstep(0.04, 0.3, svLen)
            let baseAng = scattered + (combed - scattered) * blend

            let L = lenParam * (0.8 + 0.5 * mg)
            let z = Float(0.9 - 0.85 * (0.65 * mg + 0.35 * depth))
            let ix = rx * aspect
            let iy = ry
            let rqx = ix * windX + iy * windY
            let rqy = -ix * windY + iy * windX

            gRaw[i] = SIMD4<Float>(Float(rx * wf), Float(ry * hf), Float(L / Double(Self.segCount)), Float(0.5 * widParam))
            sRaw[i] = SIMD4<Float>(Float(baseAng), Float(curl), Float(ownPhase), z)
            rRaw[i] = SIMD2<Float>(Float(rqx), Float(rqy))
            zRaw[i] = z
            oRaw[i] = Int32(i)
        }

        // Front-to-back sort (ascending z, reverse index tie-break matching src/field.js)
        var orderSlice = UnsafeMutableBufferPointer(start: oRaw, count: count)
        orderSlice.sort { a, b in
            let za = zRaw[Int(a)], zb = zRaw[Int(b)]
            if za != zb { return za < zb }
            return a > b
        }

        guard let baseVertBuf = device.makeBuffer(bytes: baseVerts, length: baseVerts.count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared),
              let indexBuf = device.makeBuffer(bytes: indices, length: indices.count * MemoryLayout<UInt16>.stride, options: .storageModeShared),
              let geomBuf = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let staticBuf = device.makeBuffer(length: count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let rqBuf = device.makeBuffer(length: count * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
        else {
            throw BakerError.metalInitFailed("strand buffers")
        }

        let gDst = geomBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let sDst = staticBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let rDst = rqBuf.contents().bindMemory(to: SIMD2<Float>.self, capacity: count)
        for i in 0..<count {
            let src = Int(oRaw[i])
            gDst[i] = gRaw[src]
            sDst[i] = sRaw[src]
            rDst[i] = rRaw[src]
        }

        return (baseVertBuf, indexBuf, geomBuf, staticBuf, rqBuf, count)
    }

    private func cullOccludedStrands(
        queue: MTLCommandQueue,
        idPSO: MTLRenderPipelineState,
        cullPSO: MTLComputePipelineState,
        depthState: MTLDepthStencilState,
        baseVertBuf: MTLBuffer,
        indexBuf: MTLBuffer,
        geomBuf: MTLBuffer,
        staticBuf: MTLBuffer,
        rqBuf: MTLBuffer,
        noiseTex: MTLTexture,
        baseUniforms: FieldUniforms,
        count: Int,
        width W: Int,
        height H: Int,
        transientStorage: MTLStorageMode
    ) throws -> (geomBuf: MTLBuffer, staticBuf: MTLBuffer, rqBuf: MTLBuffer, keptCount: Int) {
        let idTex = try makePrivateTex(width: W, height: H, format: .r32Uint, usage: [.renderTarget, .shaderRead])
        let depthDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .depth32Float, width: W, height: H, mipmapped: false)
        depthDesc.storageMode = transientStorage
        depthDesc.usage = [.renderTarget]
        guard let idDepth = device.makeTexture(descriptor: depthDesc) else {
            throw BakerError.metalInitFailed("idDepth")
        }

        let maskWords = (count + 1 + 31) / 32
        guard let visMaskBuf = device.makeBuffer(length: maskWords * MemoryLayout<UInt32>.stride, options: .storageModeShared) else {
            throw BakerError.metalInitFailed("visMaskBuf")
        }
        memset(visMaskBuf.contents(), 0, maskWords * MemoryLayout<UInt32>.stride)

        let phases = 12
        let sampleW = (W + 1) / 2
        let sampleH = (H + 1) / 2
        let tau: Float = 2.0 * .pi

        var u = baseUniforms
        for k in 0..<phases {
            try autoreleasepool {
                guard let cmd = queue.makeCommandBuffer() else {
                    throw BakerError.commandBufferFailed("cull phase \(k)")
                }
                let t = Float(k) / Float(phases)
                u.t = t
                u.lean = 0.3 * sin(tau * t)

                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = idTex
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].storeAction = .store
                rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                rpd.depthAttachment.texture = idDepth
                rpd.depthAttachment.loadAction = .clear
                rpd.depthAttachment.storeAction = .dontCare
                rpd.depthAttachment.clearDepth = 1.0

                if let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) {
                    enc.setCullMode(.none)
                    enc.setDepthStencilState(depthState)
                    enc.setRenderPipelineState(idPSO)
                    enc.setVertexBuffer(baseVertBuf, offset: 0, index: 0)
                    enc.setVertexBuffer(geomBuf, offset: 0, index: 1)
                    enc.setVertexBuffer(staticBuf, offset: 0, index: 2)
                    enc.setVertexBuffer(rqBuf, offset: 0, index: 3)
                    enc.setVertexBytes(&u, length: MemoryLayout<FieldUniforms>.stride, index: 4)
                    enc.setVertexTexture(noiseTex, index: 0)
                    enc.drawIndexedPrimitives(
                        type: .triangle,
                        indexCount: Self.segCount * 6,
                        indexType: .uint16,
                        indexBuffer: indexBuf,
                        indexBufferOffset: 0,
                        instanceCount: count
                    )
                    enc.endEncoding()
                }

                if let enc = cmd.makeComputeCommandEncoder() {
                    enc.setComputePipelineState(cullPSO)
                    enc.setTexture(idTex, index: 0)
                    enc.setBuffer(visMaskBuf, offset: 0, index: 0)
                    dispatch2D(enc, pso: cullPSO, width: sampleW, height: sampleH)
                    enc.endEncoding()
                }

                cmd.commit()
                cmd.waitUntilCompleted()
                if let err = cmd.error {
                    throw BakerError.commandBufferFailed(err.localizedDescription)
                }
            }
        }

        purge(idTex)

        let maskPtr = visMaskBuf.contents().bindMemory(to: UInt32.self, capacity: maskWords)
        var kept = 0
        for i in 0..<count {
            let id = i + 1
            if (maskPtr[id >> 5] & (1 << (id & 31))) != 0 {
                kept += 1
            }
        }

        if kept == 0 || kept >= Int(Double(count) * 0.95) {
            purge(visMaskBuf)
            return (geomBuf, staticBuf, rqBuf, count)
        }

        guard let newGeom = device.makeBuffer(length: kept * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let newStatic = device.makeBuffer(length: kept * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared),
              let newRq = device.makeBuffer(length: kept * MemoryLayout<SIMD2<Float>>.stride, options: .storageModeShared)
        else {
            purge(visMaskBuf)
            return (geomBuf, staticBuf, rqBuf, count)
        }

        let gSrc = geomBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let sSrc = staticBuf.contents().bindMemory(to: SIMD4<Float>.self, capacity: count)
        let rSrc = rqBuf.contents().bindMemory(to: SIMD2<Float>.self, capacity: count)
        let gDst = newGeom.contents().bindMemory(to: SIMD4<Float>.self, capacity: kept)
        let sDst = newStatic.contents().bindMemory(to: SIMD4<Float>.self, capacity: kept)
        let rDst = newRq.contents().bindMemory(to: SIMD2<Float>.self, capacity: kept)

        var dst = 0
        for i in 0..<count {
            let id = i + 1
            if (maskPtr[id >> 5] & (1 << (id & 31))) != 0 {
                gDst[dst] = gSrc[i]
                sDst[dst] = sSrc[i]
                rDst[dst] = rSrc[i]
                dst += 1
            }
        }

        purge(visMaskBuf, geomBuf, staticBuf, rqBuf)
        return (newGeom, newStatic, newRq, kept)
    }

    // MARK: - Helpers

    private func computeSunVectors(lightRad: Double, t: Double) -> (SIMD3<Float>, SIMD3<Float>) {
        let tau = 2.0 * Double.pi
        let az = lightRad + 0.7 * sin(tau * t) + 0.15 * sin(tau * 2.0 * t + 1.3)
        let el = 0.8 + 0.25 * sin(tau * t + 2.1)
        let sx = cos(az)
        let sy = sin(az)
        let sz = el
        let invLen = 1.0 / sqrt(sx * sx + sy * sy + sz * sz)
        let sun = SIMD3<Float>(Float(sx * invLen), Float(sy * invLen), Float(sz * invLen))
        let hx = Double(sun.x)
        let hy = Double(sun.y)
        let hz = Double(sun.z) + 1.0
        let hInv = 1.0 / sqrt(hx * hx + hy * hy + hz * hz)
        let half = SIMD3<Float>(Float(hx * hInv), Float(hy * hInv), Float(hz * hInv))
        return (sun, half)
    }

    private func glyphTemplates(scale: Int) throws -> [Float16] {
        guard let atlas = resources.breezeAtlas(scale: scale) else {
            throw BakerError.metalInitFailed("Character atlas")
        }
        return atlas.templates
    }

    private func makePrivateTex(width: Int, height: Int, format: MTLPixelFormat, usage: MTLTextureUsage) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.storageMode = .private
        desc.usage = usage
        guard let tex = device.makeTexture(descriptor: desc) else {
            throw BakerError.metalInitFailed("makePrivateTex \(width)x\(height)")
        }
        return tex
    }

    private func makeComputePipeline(_ name: String) throws -> MTLComputePipelineState {
        guard let fn = library.makeFunction(name: name) else {
            throw BakerError.pipelineFailed("missing kernel \(name)")
        }
        return try device.makeComputePipelineState(function: fn)
    }

    private func makeRenderPipeline(
        vertex: String,
        fragment: String,
        colorFormat: MTLPixelFormat,
        depthFormat: MTLPixelFormat,
        sampleCount: Int
    ) throws -> MTLRenderPipelineState {
        guard let vfn = library.makeFunction(name: vertex),
              let ffn = library.makeFunction(name: fragment)
        else {
            throw BakerError.pipelineFailed("missing shader \(vertex)/\(fragment)")
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vfn
        desc.fragmentFunction = ffn
        desc.colorAttachments[0].pixelFormat = colorFormat
        desc.depthAttachmentPixelFormat = depthFormat
        desc.rasterSampleCount = sampleCount
        return try device.makeRenderPipelineState(descriptor: desc)
    }

    private func dispatch2D(_ enc: MTLComputeCommandEncoder, pso: MTLComputePipelineState, width: Int, height: Int) {
        let tw = min(16, pso.threadExecutionWidth)
        let th = max(1, min(16, pso.maxTotalThreadsPerThreadgroup / tw))
        let tgSize = MTLSize(width: tw, height: th, depth: 1)
        let gridSize = MTLSize(width: width, height: height, depth: 1)
        enc.dispatchThreads(gridSize, threadsPerThreadgroup: tgSize)
    }
}

extension MetalBaker {
    func bakeBreezeCharacters(image: CGImage, config: RenderConfig) throws -> BreezeLayers {
        guard let queue = commandQueue,
              let atlas = resources.breezeAtlas(scale: config.scale) else {
            throw BakerError.metalInitFailed("Breeze character atlas or queue")
        }
        let width = config.gridWidth
        let height = config.gridHeight
        let aspect = Double(width) / Double(height)
        let cropped = try autoreleasepool { try cropImage(image, targetAspect: aspect) }
        let maps = try autoreleasepool { try deriveMaps(from: cropped, queue: queue) }
        let photo = try autoreleasepool { try makePhotoTexture(from: cropped, width: width, height: height, queue: queue) }
        // Keep the 5x7 bitmap style strictly two-tone within each cell.
        let includeDetail = config.scale > 1
        let detail = try makePrivateTex(width: includeDetail ? width / 2 : 1, height: includeDetail ? height / 2 : 1,
                                        format: .r8Snorm, usage: [.shaderRead, .shaderWrite])
        let colours = try makeComputePipeline("breezeColoursKernel")
        let reduce = try makeComputePipeline("breezeReducePackKernel")
        let collect = try makeComputePipeline("collectBreezeGlyphsKernel")
        let packed = try makePrivateTex(width: config.cols * 2, height: config.rows, format: .rgba8Unorm,
                                        usage: [.shaderWrite, .shaderRead])
        defer { purge(maps.texture, photo, packed) }
        let colourSamples = max(12, Int((config.loopSeconds * 6).rounded()))
        let motionWidth = (config.cols + 1) / 2
        let motionHeight = (config.rows + 1) / 2
        let motionRowBytes = (motionWidth * 2 + 15) / 16 * 16
        let motionBytes = includeDetail ? motionRowBytes * motionHeight * colourSamples : 16
        let cellCount = config.cols * config.rows
        let colourBytes = cellCount * colourSamples * MemoryLayout<UInt32>.stride
        let batchFrames = min(config.frameCount, 32)
        guard let cells = device.makeBuffer(length: colourBytes, options: .storageModePrivate),
              let motion = device.makeBuffer(length: motionBytes, options: .storageModePrivate),
              let staging = device.makeBuffer(length: cellCount * batchFrames, options: .storageModeShared) else {
            throw BakerError.metalInitFailed("Breeze buffers")
        }
        defer { purge(staging) }

        let wind = config.windDegrees.map { Double($0) * .pi / 180 } ?? maps.dominant
        var settings = EffectReduceUniforms(
            cols: UInt32(config.cols), rows: UInt32(config.rows),
            invRes: SIMD2(1 / Float(width), 1 / Float(height)),
            cell: SIMD2(Float(config.cellW), Float(config.cellH)),
            scale: Float(config.scale), t: 0, windRad: Float(wind), lightRad: 0,
            aspect: Float(aspect), amp: config.amp, sat: 0.97, glyphBoost: 1.82, highlightBoost: 1.3
        )
        var glyphs = BreezeGlyphStream.Builder(cellCount: cellCount)
        let stabilizer = try GlyphStabilizer(cellCount: cellCount)
        let frames = GlyphStabilizer.frames(config.frameCount)
        for first in stride(from: frames.lowerBound, to: frames.upperBound, by: batchFrames) {
            let end = min(first + batchFrames, frames.upperBound)
            try autoreleasepool {
                guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else {
                    throw BakerError.metalInitFailed("Breeze encoder")
                }
                if first == frames.lowerBound && includeDetail {
                    let detailPipeline = try makeComputePipeline("breezeDetailKernel")
                    encoder.setComputePipelineState(detailPipeline)
                    encoder.setTexture(photo, index: 0)
                    encoder.setTexture(detail, index: 1)
                    encoder.setBytes(&settings, length: MemoryLayout<EffectReduceUniforms>.stride, index: 1)
                    dispatch2D(encoder, pso: detailPipeline, width: detail.width, height: detail.height)
                }
                encoder.setTexture(maps.texture, index: 1)
                if first == frames.lowerBound {
                    encoder.setComputePipelineState(colours)
                    encoder.setTexture(photo, index: 0)
                    var rowBytes = UInt32(motionRowBytes)
                    encoder.setBuffer(motion, offset: 0, index: 2)
                    encoder.setBytes(&rowBytes, length: MemoryLayout<UInt32>.stride, index: 3)
                    encoder.setBuffer(cells, offset: 0, index: 0)
                    encoder.setBytes(&settings, length: MemoryLayout<EffectReduceUniforms>.stride, index: 1)
                    encoder.dispatchThreads(MTLSize(width: config.cols, height: config.rows, depth: colourSamples),
                                            threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
                }
                atlas.templates.withUnsafeBytes {
                    encoder.setBytes($0.baseAddress!, length: $0.count, index: 4)
                }
                for frame in first..<end {
                    settings.t = GlyphStabilizer.phase(frame, count: config.frameCount)
                    encoder.setComputePipelineState(reduce)
                    encoder.setTexture(photo, index: 0)
                    encoder.setTexture(packed, index: 2)
                    encoder.setBytes(&settings, length: MemoryLayout<EffectReduceUniforms>.stride, index: 0)
                    dispatch2D(encoder, pso: reduce, width: config.cols, height: config.rows)

                    var frameOffset = UInt32((frame - first) * cellCount)
                    encoder.setComputePipelineState(collect)
                    encoder.setTexture(packed, index: 0)
                    encoder.setBuffer(staging, offset: 0, index: 0)
                    encoder.setBytes(&frameOffset, length: MemoryLayout<UInt32>.stride, index: 1)
                    dispatch2D(encoder, pso: collect, width: config.cols, height: config.rows)
                }
                encoder.endEncoding()
                command.commit()
                command.waitUntilCompleted()
                if let error = command.error { throw BakerError.commandBufferFailed(error.localizedDescription) }
            }
            let bytes = staging.contents().assumingMemoryBound(to: UInt8.self)
            for i in 0..<(end - first) {
                if let frame = stabilizer.push(bytes + i * cellCount) { glyphs.append(frame) }
            }
        }
        let unpack = BreezeUnpackUniforms(cellStepUv: settings.cell * settings.invRes,
                                          glyphBoost: settings.glyphBoost, highlightBoost: settings.highlightBoost)
        return BreezeLayers(atlas: atlas.texture, detail: detail, motionBuffer: motion, motionRowBytes: motionRowBytes,
                            cells: cells, unpack: unpack, glyphs: try glyphs.finish(),
                            colourSamples: colourSamples, frameCount: config.frameCount)
    }
}
