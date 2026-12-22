import Foundation
import os
import IOSurface
import Metal
import QuartzCore
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum PlayerError: Error, LocalizedError {
    case pipelineFailed(String)
    case textureFailed(String)

    var errorDescription: String? {
        switch self {
        case .pipelineFailed(let m): return "Player pipeline failed: \(m)"
        case .textureFailed(let m): return "Player texture failed: \(m)"
        }
    }
}

private struct BlitUniforms {
    var invCellDrawable: SIMD2<Float>
    var cols: UInt32
    var rows: UInt32
    var invPhysicalScale: Float
    var atlasCellW: UInt32
    var atlasCellH: UInt32
    var atlasWidth: UInt32
    var isExactAtlas: UInt32
    var frameCellOffset: UInt32
}

private struct PlanarApplyUniforms {
    var cellCount: UInt32
    var isDelta: UInt32
}

struct BreezeGlyphStream {
    private let keyframes: MmapBuffer<UInt8>
    private let patches: MmapBuffer<UInt32>
    private let keyOffsets: [Int]
    private let patchOffsets: [Int]

    struct Builder {
        private var keyframes = [UInt8]()
        private var patches = [UInt32]()
        private var keyOffsets = [Int]()
        private var patchOffsets = [0]
        private var previous: [UInt8]

        init(cellCount: Int) {
            precondition(cellCount < 1 << 24)
            previous = Array(repeating: 0, count: cellCount)
        }

        mutating func append(_ glyphs: UnsafeBufferPointer<UInt8>) {
            let start = patches.count
            var keyframe = keyOffsets.count.isMultiple(of: 48)
            if !keyframe {
                for i in glyphs.indices where previous[i] != glyphs[i] {
                    patches.append(UInt32(i) << 8 | UInt32(glyphs[i]))
                    if (patches.count - start) * MemoryLayout<UInt32>.stride >= glyphs.count {
                        patches.removeSubrange(start...)
                        keyframe = true
                        break
                    }
                }
            }
            keyOffsets.append(keyframe ? keyframes.count : -1)
            if keyframe { keyframes.append(contentsOf: glyphs) }
            patchOffsets.append(patches.count)
            previous.withUnsafeMutableBufferPointer { _ = $0.update(from: glyphs) }
        }

        func finish() throws -> BreezeGlyphStream {
            guard let keys = MmapBuffer<UInt8>(count: keyframes.count),
                  let changes = MmapBuffer<UInt32>(count: patches.count) else {
                throw PlayerError.textureFailed("Breeze glyph stream")
            }
            keys.baseAddress.initialize(from: keyframes, count: keyframes.count)
            if !patches.isEmpty { changes.baseAddress.initialize(from: patches, count: patches.count) }
            return BreezeGlyphStream(keyframes: keys, patches: changes, keyOffsets: keyOffsets, patchOffsets: patchOffsets)
        }
    }

    var allocatedBytes: Int {
        keyframes.byteLength + patches.byteLength + (keyOffsets.capacity + patchOffsets.capacity) * MemoryLayout<Int>.stride
    }

    func decode(_ frame: Int, after previous: Int, into glyphs: MmapBuffer<UInt8>) {
        var start = frame
        if frame != previous + 1 || keyOffsets[frame] >= 0 {
            while keyOffsets[start] < 0 { start -= 1 }
            memcpy(glyphs.baseAddress, keyframes.baseAddress + keyOffsets[start], glyphs.count)
        }
        // Patches are ordered across frames, so a seek can replay one contiguous range.
        let patchBase = patches.baseAddress
        let dstBase = glyphs.baseAddress
        for i in patchOffsets[start]..<patchOffsets[frame + 1] {
            let patch = patchBase[i]
            dstBase[Int(patch >> 8)] = UInt8(truncatingIfNeeded: patch)
        }
    }
}

struct BreezeUnpackUniforms {
    let cellStepUv: SIMD2<Float>
    let glyphBoost: Float
    let highlightBoost: Float
}

struct BreezeLayers {
    let atlas: MTLTexture
    let detail: MTLTexture
    let motionBuffer: MTLBuffer
    let motionRowBytes: Int
    let cells: MTLBuffer
    let unpack: BreezeUnpackUniforms
    let glyphs: BreezeGlyphStream
    let colourSamples: Int
    let frameCount: Int

    var allocatedBytes: UInt64 {
        UInt64(atlas.allocatedSize + detail.allocatedSize + motionBuffer.allocatedSize + cells.allocatedSize + glyphs.allocatedBytes)
    }
}

private struct BreezePlayback {
    var cellsPerPixel: SIMD2<Float>
    var currentOffset: UInt32
    var nextOffset: UInt32
    var glyphOffset: UInt32
    var columns: UInt32
    var cellWidth: UInt32
    var blend: Float
    var motionScale: SIMD2<Float>
    var phase: Float
}

// Render resources are first accessed on the serial render queue. Only the baker uses breezeAtlases.
final class MetalSharedResources {
    private let device: MTLDevice
    private let library: MTLLibrary

    init(device: MTLDevice, library: MTLLibrary) {
        self.device = device
        self.library = library
    }

    lazy var pixelPSO = blitPipeline("blitPixelFragment")
    lazy var vectorPSO = blitPipeline("blitVectorFragment")
    lazy var charsPSO = blitPipeline("blitCharsFragment")
    lazy var nativeCharsPSO = blitPipeline("blitNativeCharsFragment")
    lazy var breezeBlitPSO = blitPipeline("blitBreezeFragment")
    lazy var breezeUnpackPSO = computePipeline("unpackBreezeCellsKernel")
    lazy var applyPlanarPSO = computePipeline("applyPlanarDeltaKernel")
    lazy var pixelAtlas = GlyphData.buildPixelAtlas(device: device)
    lazy var dotRadiiBuf = GlyphData.dotRadii.withUnsafeBytes {
        device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
    }

    typealias CharsAtlas = (texture: MTLTexture, cellW: Int, cellH: Int, isBitmap: Bool)
    private var charsAtlases: [SIMD3<Int>: CharsAtlas] = [:]
    private var breezeAtlases: [Int: GlyphData.BreezeAtlas] = [:]

    func charsAtlas(scale: Int, width: Int, height: Int) -> CharsAtlas? {
        let key = SIMD3(scale, width, height)
        if let atlas = charsAtlases[key] { return atlas }
        let atlas = GlyphData.buildCharsAtlas(device: device, scale: scale, physicalCellW: width, physicalCellH: height)
        charsAtlases[key] = atlas
        return atlas
    }

    func breezeAtlas(scale: Int) -> GlyphData.BreezeAtlas? {
        if let atlas = breezeAtlases[scale] { return atlas }
        let atlas = GlyphData.buildBreezeAtlas(device: device, scale: scale)
        breezeAtlases[scale] = atlas
        return atlas
    }

    private func computePipeline(_ name: String) -> Result<MTLComputePipelineState, Error> {
        Result {
            guard let function = library.makeFunction(name: name) else {
                throw PlayerError.pipelineFailed("missing shader \(name)")
            }
            return try device.makeComputePipelineState(function: function)
        }
    }

    private func blitPipeline(_ fragment: String) -> Result<MTLRenderPipelineState, Error> {
        Result {
            guard let vertex = library.makeFunction(name: "fullscreenVertex"),
                  let function = library.makeFunction(name: fragment) else {
                throw PlayerError.pipelineFailed("missing shader fullscreenVertex/\(fragment)")
            }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertex
            descriptor.fragmentFunction = function
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            return try device.makeRenderPipelineState(descriptor: descriptor)
        }
    }
}

private final class BreezeCache {
    let layers: BreezeLayers
    let cells: MTLBuffer
    let motion: MTLTexture
    private let currentGlyphs: MmapBuffer<UInt8>
    private let glyphBuffers: [MTLBuffer]
    private var lastGlyphFrame = -1
    private var glyphSlot = 0
    private var activeColourSlots = [-1, -1, -1]
    var glyphs: MTLBuffer { glyphBuffers[glyphSlot] }

    init(device: MTLDevice, layers: BreezeLayers, cols: Int, rows: Int, scale: Int) throws {
        self.layers = layers
        let count = cols * rows
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rg8Snorm
        descriptor.width = scale > 1 ? (cols + 1) / 2 : 1
        descriptor.height = scale > 1 ? (rows + 1) / 2 : 1
        descriptor.depth = scale > 1 ? 3 : 1
        descriptor.storageMode = .private
        descriptor.usage = .shaderRead
        guard let motion = device.makeTexture(descriptor: descriptor),
              let cells = device.makeBuffer(length: 3 * count * MemoryLayout<SIMD2<UInt32>>.stride, options: .storageModePrivate),
              let currentGlyphs = MmapBuffer<UInt8>(count: count) else {
            throw PlayerError.textureFailed("Breeze playback cache")
        }
        self.motion = motion
        self.cells = cells
        self.currentGlyphs = currentGlyphs
        glyphBuffers = try (0..<3).map { _ in
            guard let buffer = device.makeBuffer(length: count, options: [.storageModeShared, .cpuCacheModeWriteCombined]) else {
                throw PlayerError.textureFailed("Breeze glyph buffer")
            }
            return buffer
        }
    }

    func prepareGlyphs(_ frame: Int) {
        guard frame != lastGlyphFrame else { return }
        layers.glyphs.decode(frame, after: lastGlyphFrame, into: currentGlyphs)
        glyphSlot = (glyphSlot + 1) % glyphBuffers.count
        memcpy(glyphs.contents(), currentGlyphs.baseAddress, currentGlyphs.count)
        lastGlyphFrame = frame
    }

    func prepareColours(_ frame: Int, on command: MTLCommandBuffer, resources: MetalSharedResources,
                        cols: Int, rows: Int) throws -> Int {
        let current = frame * layers.colourSamples / layers.frameCount
        let next = (current + 1) % layers.colourSamples
        let cached = activeColourSlots.firstIndex(of: current)
        let slot = cached ?? 0
        let nextSlot = (slot + 1) % 3
        if cached != nil && activeColourSlots[nextSlot] == next { return slot }

        let pipeline = try resources.breezeUnpackPSO.get()
        guard let encoder = command.makeComputeCommandEncoder() else {
            throw PlayerError.pipelineFailed("Breeze unpack encoder")
        }
        encoder.setComputePipelineState(pipeline)
        encoder.setBuffer(layers.cells, offset: 0, index: 0)
        encoder.setBuffer(cells, offset: 0, index: 1)
        var uniforms = layers.unpack
        encoder.setBytes(&uniforms, length: MemoryLayout<BreezeUnpackUniforms>.stride, index: 2)
        func unpack(_ sample: Int, into index: Int) {
            let count = cols * rows
            var offsets = SIMD2(UInt32(sample * count), UInt32(index * count))
            encoder.setBytes(&offsets, length: MemoryLayout<SIMD2<UInt32>>.stride, index: 3)
            encoder.dispatchThreads(MTLSize(width: cols, height: rows, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 8, depth: 1))
        }
        if cached == nil { unpack(current, into: slot) }
        unpack(next, into: nextSlot)
        encoder.endEncoding()

        if motion.depth > 1 {
            guard let blit = command.makeBlitCommandEncoder() else {
                throw PlayerError.pipelineFailed("Breeze motion encoder")
            }
            func copyMotion(_ sample: Int, into index: Int) {
                let sliceBytes = layers.motionRowBytes * motion.height
                blit.copy(from: layers.motionBuffer, sourceOffset: sample * sliceBytes,
                          sourceBytesPerRow: layers.motionRowBytes, sourceBytesPerImage: sliceBytes,
                          sourceSize: MTLSize(width: motion.width, height: motion.height, depth: 1),
                          to: motion, destinationSlice: 0, destinationLevel: 0,
                          destinationOrigin: MTLOrigin(x: 0, y: 0, z: index))
            }
            if cached == nil { copyMotion(current, into: slot) }
            copyMotion(next, into: nextSlot)
            blit.endEncoding()
        }
        if cached == nil {
            activeColourSlots[0] = current
            activeColourSlots[2] = -1
        }
        activeColourSlots[nextSlot] = next
        return slot
    }
}

final class MetalPlayer {
    private typealias SurfaceSeed = (id: IOSurfaceID, seed: UInt32)
    private let renderedSurfaces = OSAllocatedUnfairLock(initialState: [SurfaceSeed]())
    private let pass = MTLRenderPassDescriptor()

    struct SurfaceUpdate {
        let player: MetalPlayer
        let surface: IOSurfaceRef

        func complete() {
            let entry = (IOSurfaceGetID(surface), IOSurfaceGetSeed(surface))
            player.renderedSurfaces.withLock { surfaces in
                if let index = surfaces.firstIndex(where: { $0.id == entry.0 }) {
                    surfaces[index] = entry
                } else {
                    if surfaces.count == 3 { surfaces.removeFirst() }
                    surfaces.append(entry)
                }
            }
        }
    }

    private func canLoad(_ texture: MTLTexture) -> (reusable: Bool, update: SurfaceUpdate?) {
        guard let surface = texture.iosurface else { return (false, nil) }
        let id = IOSurfaceGetID(surface)
        let seed = IOSurfaceGetSeed(surface)
        let reusable = renderedSurfaces.withLock { surfaces in
            guard let index = surfaces.firstIndex(where: { $0.id == id }) else { return false }
            return surfaces.remove(at: index).seed == seed
        }
        return (reusable, SurfaceUpdate(player: self, surface: surface))
    }

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let frameSource: FrameLoopSource?
    private let breeze: BreezeCache?
    let gridWidth: Int
    let gridHeight: Int
    let scale: Int
    let cols: Int
    let rows: Int

    private let resources: MetalSharedResources
    private let directLoopBuffer: MTLBuffer? // zero-copy GPU buffer directly over InMemoryFrameLoop MmapBuffer
    private let stagingBuffers: [MTLBuffer] // triple-buffered write-combined linear shared buffers
    private let gpuPackedBuf: MTLBuffer?    // private GPU buffer reconstructed by applyPlanarDeltaKernel
    private var currentSlot: Int = 0
    private var lastDecodedFrameIndex: Int = -1
    private var cpuPlanarScratch: UnsafeMutableRawPointer? = nil
    private var cpuDeltaScratch: UnsafeMutableRawPointer? = nil

    private var charsAtlas: MetalSharedResources.CharsAtlas?
    private var targetCharsCellW: Int
    private var targetCharsCellH: Int

    private let metrics = OSAllocatedUnfairLock(initialState: (gpu: 0.0, cpu: 0.0))
    var lastGpuTimeMs: Double { metrics.withLock { $0.gpu } }
    var lastCpuEncodeTimeMs: Double { metrics.withLock { $0.cpu } }

    convenience init(
        device: MTLDevice,
        library: MTLLibrary,
        cacheReader: CacheReader,
        gridWidth: Int,
        gridHeight: Int,
        scale: Int,
        physicalOutputWidth: Int? = nil,
        physicalOutputHeight: Int? = nil,
        commandQueue: MTLCommandQueue? = nil,
        sharedResources: MetalSharedResources? = nil
    ) throws {
        try self.init(
            device: device,
            library: library,
            frameSource: cacheReader,
            gridWidth: gridWidth,
            gridHeight: gridHeight,
            scale: scale,
            physicalOutputWidth: physicalOutputWidth,
            physicalOutputHeight: physicalOutputHeight,
            commandQueue: commandQueue,
            sharedResources: sharedResources
        )
    }

    init(
        device: MTLDevice,
        library: MTLLibrary,
        frameSource: FrameLoopSource?,
        breeze: BreezeLayers? = nil,
        gridWidth: Int,
        gridHeight: Int,
        scale: Int,
        physicalOutputWidth: Int? = nil,
        physicalOutputHeight: Int? = nil,
        commandQueue: MTLCommandQueue? = nil,
        sharedResources: MetalSharedResources? = nil
    ) throws {
        self.device = device
        guard let queue = commandQueue ?? device.makeCommandQueue() else {
            throw PlayerError.pipelineFailed("makeCommandQueue failed")
        }
        self.commandQueue = queue
        precondition(frameSource != nil || breeze != nil)
        self.frameSource = frameSource
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        self.scale = max(1, min(4, scale))
        let cellWidth = GlyphData.cellW * self.scale
        let cellHeight = GlyphData.cellH * self.scale
        self.cols = frameSource?.cols ?? (gridWidth + cellWidth - 1) / cellWidth
        self.rows = frameSource?.rows ?? (gridHeight + cellHeight - 1) / cellHeight

        resources = sharedResources ?? MetalSharedResources(device: device, library: library)
        if let breeze {
            self.breeze = try BreezeCache(device: device, layers: breeze, cols: cols, rows: rows, scale: self.scale)
        } else {
            self.breeze = nil
        }
        pass.colorAttachments[0].storeAction = .store
        let ratioX = max(1, Double(physicalOutputWidth ?? gridWidth) / Double(gridWidth))
        let ratioY = max(1, Double(physicalOutputHeight ?? gridHeight) / Double(gridHeight))
        targetCharsCellW = Int(ceil(Double(cellWidth) * ratioX))
        targetCharsCellH = Int(ceil(Double(cellHeight) * ratioY))

        if let memLoop = frameSource as? InMemoryFrameLoop,
           let directBuf = memLoop.makeZeroCopyMetalBuffer(device: device) {
            // Zero-copy direct GPU read from page-aligned anonymous RAM: 0 CPU copy, 0 LZ4 decode, 0 compute pass!
            self.directLoopBuffer = directBuf
            self.stagingBuffers = []
            self.gpuPackedBuf = nil
        } else if let frameSource {
            self.directLoopBuffer = nil
            // Triple-buffered write-combined shared MTLBuffers (~476 KB each at 4K scale=2).
            // Write-combined avoids polluting CPU L1/L2 caches of foreground applications.
            var buffers: [MTLBuffer] = []
            buffers.reserveCapacity(3)
            for _ in 0..<3 {
                guard let buf = device.makeBuffer(
                    length: frameSource.rawFrameBytes,
                    options: [.storageModeShared, .cpuCacheModeWriteCombined]
                ) else {
                    throw PlayerError.textureFailed("staging buffer")
                }
                buffers.append(buf)
            }
            self.stagingBuffers = buffers

            guard let packedBuf = device.makeBuffer(
                length: frameSource.rawFrameBytes,
                options: .storageModePrivate
            ) else {
                throw PlayerError.textureFailed("gpuPackedBuf")
            }
            self.gpuPackedBuf = packedBuf
        } else {
            self.directLoopBuffer = nil
            self.stagingBuffers = []
            self.gpuPackedBuf = nil
        }
    }

    deinit {
        cpuPlanarScratch?.deallocate()
        cpuDeltaScratch?.deallocate()
    }

    func updateCharsAtlasIfNeeded(physicalOutputWidth: Int, physicalOutputHeight: Int) {
        let baseCellW = GlyphData.cellW * scale
        let baseCellH = GlyphData.cellH * scale
        let ratioX = max(1.0, Double(physicalOutputWidth) / Double(max(1, gridWidth)))
        let ratioY = max(1.0, Double(physicalOutputHeight) / Double(max(1, gridHeight)))
        let targetW = Int(ceil(Double(baseCellW) * ratioX))
        let targetH = Int(ceil(Double(baseCellH) * ratioY))
        if targetW == targetCharsCellW && targetH == targetCharsCellH { return }
        targetCharsCellW = targetW
        targetCharsCellH = targetH
        charsAtlas = nil
    }

    private enum PreparedFrame {
        case breeze(BreezeCache, Int)
        case readyBuffer(MTLBuffer, cellOffset: UInt32)
        case applyPlanar(staging: MTLBuffer, destination: MTLBuffer, isDelta: Bool, frame: Int)
    }

    private func nextStagingBuffer() -> MTLBuffer {
        let slot = currentSlot
        currentSlot = (currentSlot + 1) % stagingBuffers.count
        return stagingBuffers[slot]
    }

    private func prepareFrame(_ frameIndex: Int, style: GlyphStyle) throws -> PreparedFrame {
        if style == .chars, let breeze {
            let count = breeze.layers.frameCount
            let frame = ((frameIndex % count) + count) % count
            breeze.prepareGlyphs(frame)
            return .breeze(breeze, frame)
        }
        guard let frameSource else { throw PlayerError.textureFailed("Missing cell loop") }
        let count = max(1, frameSource.frameCount)
        let f = ((frameIndex % count) + count) % count

        // Fastest zero-copy path: GPU reads frame f directly from page-aligned anonymous RAM!
        if let directBuf = directLoopBuffer {
            let cellOffset = UInt32(f * cols * rows)
            return .readyBuffer(directBuf, cellOffset: cellOffset)
        }

        let flag = frameSource.frameFlag(at: f)
        let rawBytes = frameSource.rawFrameBytes

        // v1 interleaved path (raw or LZ4 interleaved)
        if flag == FrameIndexEntry.flagUncompressed || flag == FrameIndexEntry.flagLZ4 {
            let buf = nextStagingBuffer()
            guard frameSource.decodeRawPayload(at: f, into: buf.contents(), dstCapacity: rawBytes) else {
                throw CacheError.decompressionFailed(f)
            }
            return .readyBuffer(buf, cellOffset: 0)
        }

        // v2 planar / XOR-delta path
        // Case A: gpuPackedBuf already holds frame f -> skip decode & compute completely
        guard let packedBuf = gpuPackedBuf else { throw PlayerError.textureFailed("Missing planar buffer") }
        if f == lastDecodedFrameIndex {
            return .readyBuffer(packedBuf, cellOffset: 0)
        }

        // Case B: keyframe OR exact sequential delta (f == lastDecodedFrameIndex + 1)
        let isSequentialDelta = (flag == FrameIndexEntry.flagPlanarDelta)
            && (lastDecodedFrameIndex >= 0)
            && (f == lastDecodedFrameIndex + 1)
        if flag == FrameIndexEntry.flagPlanarKeyframe || isSequentialDelta {
            let buf = nextStagingBuffer()
            guard frameSource.decodeRawPayload(at: f, into: buf.contents(), dstCapacity: rawBytes) else {
                throw CacheError.decompressionFailed(f)
            }
            return .applyPlanar(staging: buf, destination: packedBuf, isDelta: isSequentialDelta, frame: f)
        }

        // Case C: random seek / multi-step skip to a delta frame -> reconstruct planar frame on CPU
        var kf = f
        while kf > 0 && frameSource.frameFlag(at: kf) != FrameIndexEntry.flagPlanarKeyframe {
            kf -= 1
        }
        guard frameSource.frameFlag(at: kf) == FrameIndexEntry.flagPlanarKeyframe else {
            throw CacheError.decompressionFailed(f)
        }

        let allocBytes = max(8, rawBytes)
        let planarPtr: UnsafeMutableRawPointer
        if let existing = cpuPlanarScratch {
            planarPtr = existing
        } else {
            let allocated = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: 16)
            cpuPlanarScratch = allocated
            planarPtr = allocated
        }
        let deltaPtr: UnsafeMutableRawPointer
        if let existing = cpuDeltaScratch {
            deltaPtr = existing
        } else {
            let allocated = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: 16)
            cpuDeltaScratch = allocated
            deltaPtr = allocated
        }

        guard frameSource.decodeRawPayload(at: kf, into: planarPtr, dstCapacity: rawBytes) else {
            throw CacheError.decompressionFailed(kf)
        }

        if kf < f {
            let wordCount = rawBytes / 8
            let p64 = planarPtr.assumingMemoryBound(to: UInt64.self)
            let d64 = deltaPtr.assumingMemoryBound(to: UInt64.self)
            for k in (kf + 1)...f {
                guard frameSource.decodeRawPayload(at: k, into: deltaPtr, dstCapacity: rawBytes) else {
                    throw CacheError.decompressionFailed(k)
                }
                for w in 0..<wordCount {
                    p64[w] ^= d64[w]
                }
            }
        }

        let buf = nextStagingBuffer()
        memcpy(buf.contents(), planarPtr, rawBytes)
        return .applyPlanar(staging: buf, destination: packedBuf, isDelta: false, frame: f)
    }

    // Fit whole letters at the borders. A cropped final row can hide every dot in it.
    private func textCellsPerPixel(_ target: MTLTexture) -> SIMD2<Float> {
        let columns = max(1, gridWidth / (GlyphData.cellW * scale))
        let lines = max(1, gridHeight / (GlyphData.cellH * scale))
        return SIMD2(Float(columns) / Float(target.width), Float(lines) / Float(target.height))
    }

    private func encodePrepared(_ prepared: PreparedFrame, on cmd: MTLCommandBuffer, targetTex: MTLTexture,
                                style: GlyphStyle, regions: [MTLScissorRect]) throws {
        var slot = 0
        switch prepared {
        case .applyPlanar(let staging, let destination, let isDelta, let frame):
            try encodeApplyPlanar(cmd: cmd, planarBuf: staging, packedBuf: destination, isDelta: isDelta)
            lastDecodedFrameIndex = frame
        case .breeze(let cache, let frame):
            slot = try cache.prepareColours(frame, on: cmd, resources: resources, cols: cols, rows: rows)
        case .readyBuffer: break
        }
        pass.colorAttachments[0].texture = targetTex
        pass.colorAttachments[0].loadAction = regions.isEmpty ? .dontCare : .load
        let renderEncoder = cmd.makeRenderCommandEncoder(descriptor: pass)
        pass.colorAttachments[0].texture = nil
        guard let encoder = renderEncoder else { throw PlayerError.pipelineFailed("render encoder") }
        defer { encoder.endEncoding() }
        switch prepared {
        case .breeze(let cache, let frame):
            let layers = cache.layers
            let time = frame * layers.colourSamples
            let blend = Float(time % layers.frameCount) / Float(layers.frameCount)
            var playback = BreezePlayback(
                cellsPerPixel: textCellsPerPixel(targetTex),
                currentOffset: UInt32(slot * cols * rows), nextOffset: UInt32((slot + 1) % 3 * cols * rows),
                glyphOffset: 0, columns: UInt32(cols), cellWidth: UInt32(GlyphData.cellW * scale),
                blend: blend,
                motionScale: SIMD2(0.5 / Float(cache.motion.width), 0.5 / Float(cache.motion.height)),
                phase: (Float(slot) + 0.5 + blend) / 3
            )
            encoder.setRenderPipelineState(try resources.breezeBlitPSO.get())
            encoder.setFragmentBytes(&playback, length: MemoryLayout<BreezePlayback>.stride, index: 0)
            encoder.setFragmentBuffer(cache.cells, offset: 0, index: 1)
            encoder.setFragmentBuffer(cache.glyphs, offset: 0, index: 2)
            encoder.setFragmentTexture(layers.atlas, index: 0)
            encoder.setFragmentTexture(layers.detail, index: 1)
            encoder.setFragmentTexture(cache.motion, index: 2)
        case .readyBuffer(let buffer, let offset):
            try bindCells(encoder, packedBuf: buffer, cellOffset: offset, targetTex: targetTex, style: style)
        case .applyPlanar(_, let destination, _, _):
            try bindCells(encoder, packedBuf: destination, cellOffset: 0, targetTex: targetTex, style: style)
        }
        if regions.isEmpty {
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        } else {
            for region in regions {
                encoder.setScissorRect(region)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            }
        }
    }

    private func encodeApplyPlanar(cmd: MTLCommandBuffer, planarBuf: MTLBuffer, packedBuf: MTLBuffer, isDelta: Bool) throws {
        let applyPlanarPSO = try resources.applyPlanarPSO.get()
        guard let enc = cmd.makeComputeCommandEncoder() else { throw PlayerError.pipelineFailed("planar encoder") }
        let cellCount = cols * rows
        var u = PlanarApplyUniforms(cellCount: UInt32(cellCount), isDelta: isDelta ? 1 : 0)
        enc.setComputePipelineState(applyPlanarPSO)
        enc.setBuffer(planarBuf, offset: 0, index: 0)
        enc.setBuffer(packedBuf, offset: 0, index: 1)
        enc.setBytes(&u, length: MemoryLayout<PlanarApplyUniforms>.stride, index: 2)
        let threadCount = (cellCount + 3) / 4
        let tgSize = min(applyPlanarPSO.maxTotalThreadsPerThreadgroup, 256)
        enc.dispatchThreads(
            MTLSize(width: threadCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgSize, height: 1, depth: 1)
        )
        enc.endEncoding()
    }

    func recordGpuTimeMs(_ ms: Double) {
        metrics.withLock { $0.gpu = ms }
    }

    @discardableResult
    func encodeRender(
        frameIndex: Int,
        style: GlyphStyle,
        to metalLayer: CAMetalLayer,
        on commandBuffer: MTLCommandBuffer,
        regions: [MTLScissorRect] = [],
        registerCompletion: ((SurfaceUpdate) -> Void)? = nil,
        retainResources: ((MetalPlayer, CAMetalDrawable) -> Void)? = nil,
        onPresented: ((Double) -> Void)? = nil
    ) -> Bool {
        autoreleasepool {
            guard let drawable = metalLayer.nextDrawable() else { return false }
            let encodeStart = CFAbsoluteTimeGetCurrent()
            let dstTex = drawable.texture
            let outW = dstTex.width
            let outH = dstTex.height
            guard outW > 0 && outH > 0 else { return false }

            if style == .chars && breeze == nil {
                updateCharsAtlasIfNeeded(physicalOutputWidth: outW, physicalOutputHeight: outH)
            }
            do {
                let prepared = try prepareFrame(frameIndex, style: style)
                let loadCheck: (reusable: Bool, update: SurfaceUpdate?) =
                    (!regions.isEmpty && outW == gridWidth && outH == gridHeight)
                    ? canLoad(dstTex)
                    : (false, nil)
                // Another display may commit this buffer even if encoding fails partway through.
                retainResources?(self, drawable)
                try encodePrepared(prepared, on: commandBuffer, targetTex: dstTex, style: style,
                                   regions: loadCheck.reusable ? regions : [])
                if let update = loadCheck.update {
                    if let registerCompletion {
                        registerCompletion(update)
                    } else {
                        commandBuffer.addCompletedHandler { if $0.status == .completed { update.complete() } }
                    }
                }
            } catch {
                return false
            }
            if let onPresented {
                drawable.addPresentedHandler { d in
                    if d.presentedTime > 0 {
                        onPresented(d.presentedTime)
                    }
                }
            }
            commandBuffer.present(drawable)
            metrics.withLock { $0.cpu = (CFAbsoluteTimeGetCurrent() - encodeStart) * 1000.0 }
            return true
        }
    }

    @discardableResult
    func render(frameIndex: Int, style: GlyphStyle, to metalLayer: CAMetalLayer) -> Bool {
        autoreleasepool {
            guard let cmd = commandQueue.makeCommandBuffer() else { return false }
            guard encodeRender(frameIndex: frameIndex, style: style, to: metalLayer, on: cmd) else {
                return false
            }
            cmd.addCompletedHandler { [weak self] cb in
                guard let self else { return }
                if cb.gpuEndTime > cb.gpuStartTime {
                    let ms = (cb.gpuEndTime - cb.gpuStartTime) * 1000.0
                    self.recordGpuTimeMs(ms)
                }
            }
            cmd.commit()
            return true
        }
    }

    // Offscreen render for steady-state benchmarking & self-test
    func renderOffscreen(
        frameIndex: Int,
        style: GlyphStyle,
        to targetTex: MTLTexture,
        regions: [MTLScissorRect] = []
    ) throws -> (decodeUploadMs: Double, gpuMs: Double) {
        try autoreleasepool {
            guard let cmd = commandQueue.makeCommandBuffer() else {
                throw PlayerError.pipelineFailed("makeCommandBuffer failed")
            }

            let t0 = CFAbsoluteTimeGetCurrent()
            let prepared = try prepareFrame(frameIndex, style: style)
            let decodeUploadMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

            try encodePrepared(prepared, on: cmd, targetTex: targetTex, style: style, regions: regions)
            cmd.commit()
            cmd.waitUntilCompleted()
            if let err = cmd.error {
                throw err
            }
            let gpuMs = max(0.0, (cmd.gpuEndTime - cmd.gpuStartTime) * 1000.0)
            recordGpuTimeMs(gpuMs)
            return (decodeUploadMs, gpuMs)
        }
    }

    // Renders a single frame in the requested style into a CGImage for visual inspection / self-test
    func renderFrameToCGImage(
        frameIndex: Int,
        style: GlyphStyle,
        outputWidth: Int,
        outputHeight: Int,
        reusableTarget: MTLTexture? = nil
    ) -> CGImage? {
        autoreleasepool {
            if style == .chars && breeze == nil {
                updateCharsAtlasIfNeeded(physicalOutputWidth: outputWidth, physicalOutputHeight: outputHeight)
            }
            let target: MTLTexture
            if let rt = reusableTarget, rt.width == outputWidth, rt.height == outputHeight {
                target = rt
            } else {
                let desc = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm,
                    width: outputWidth,
                    height: outputHeight,
                    mipmapped: false
                )
                desc.storageMode = .shared
                desc.usage = [.renderTarget, .shaderRead]
                guard let tex = device.makeTexture(descriptor: desc) else { return nil }
                target = tex
            }

            do {
                _ = try renderOffscreen(frameIndex: frameIndex, style: style, to: target)
            } catch {
                return nil
            }

            let rowBytes = outputWidth * 4
            let byteCount = rowBytes * outputHeight
            guard let mmapBuf = MmapBuffer<UInt8>(count: byteCount) else { return nil }
            target.getBytes(
                mmapBuf.baseAddress,
                bytesPerRow: rowBytes,
                from: MTLRegionMake2D(0, 0, outputWidth, outputHeight),
                mipmapLevel: 0
            )

            // Transfer MmapBuffer lifetime to CGDataProvider so munmap runs immediately when CGImage is freed
            let unmanaged = Unmanaged.passRetained(mmapBuf)
            let releaseCallback: CGDataProviderReleaseDataCallback = { info, _, _ in
                guard let info else { return }
                Unmanaged<MmapBuffer<UInt8>>.fromOpaque(info).release()
            }
            guard let provider = CGDataProvider(
                dataInfo: unmanaged.toOpaque(),
                data: mmapBuf.baseAddress,
                size: byteCount,
                releaseData: releaseCallback
            ) else {
                unmanaged.release()
                return nil
            }
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            return CGImage(
                width: outputWidth,
                height: outputHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: rowBytes,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }
    }

    static func savePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw PlayerError.textureFailed("CGImageDestinationCreateWithURL failed for \(url.path)")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw PlayerError.textureFailed("CGImageDestinationFinalize failed for \(url.path)")
        }
    }

    private func bindCells(_ enc: MTLRenderCommandEncoder, packedBuf: MTLBuffer, cellOffset: UInt32, targetTex: MTLTexture, style: GlyphStyle) throws {
        if style == .chars && charsAtlas == nil {
            charsAtlas = resources.charsAtlas(scale: scale, width: targetCharsCellW, height: targetCharsCellH)
        }
        let charsCellW = charsAtlas?.cellW ?? targetCharsCellW
        let charsCellH = charsAtlas?.cellH ?? targetCharsCellH
        let outW = targetTex.width
        let outH = targetTex.height
        let cellW = Float(GlyphData.cellW * scale)
        let cellH = Float(GlyphData.cellH * scale)
        let gridToOutX = Float(gridWidth) / Float(outW)
        let gridToOutY = Float(gridHeight) / Float(outH)
        let invCellDrawable = style == .chars ? textCellsPerPixel(targetTex)
            : SIMD2<Float>(gridToOutX / cellW, gridToOutY / cellH)
        let invPhysicalScale = min(gridToOutX, gridToOutY) / Float(scale)

        let drawableCellW = Float(outW) * cellW / Float(gridWidth)
        let drawableCellH = Float(outH) * cellH / Float(gridHeight)
        let isExactAtlas = charsAtlas?.isBitmap == true
            || (abs(drawableCellW - Float(charsCellW)) < 1e-3 && abs(drawableCellH - Float(charsCellH)) < 1e-3)

        var u = BlitUniforms(
            invCellDrawable: invCellDrawable,
            cols: UInt32(cols),
            rows: UInt32(rows),
            invPhysicalScale: invPhysicalScale,
            atlasCellW: UInt32(charsCellW),
            atlasCellH: UInt32(charsCellH),
            atlasWidth: UInt32(charsCellW * GlyphData.glyphCount),
            isExactAtlas: isExactAtlas ? 1 : 0,
            frameCellOffset: cellOffset
        )

        GlyphData.covers.withUnsafeBytes {
            enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 3)
        }
        switch style {
        case .pixel:
            guard let pixelAtlas = resources.pixelAtlas else { throw PlayerError.textureFailed("pixelAtlas") }
            enc.setRenderPipelineState(try resources.pixelPSO.get())
            enc.setFragmentBytes(&u, length: MemoryLayout<BlitUniforms>.stride, index: 0)
            enc.setFragmentBuffer(packedBuf, offset: 0, index: 2)
            enc.setFragmentTexture(pixelAtlas, index: 1)
        case .vector:
            guard let dotRadiiBuf = resources.dotRadiiBuf else { throw PlayerError.textureFailed("dotRadiiBuf") }
            enc.setRenderPipelineState(try resources.vectorPSO.get())
            enc.setFragmentBytes(&u, length: MemoryLayout<BlitUniforms>.stride, index: 0)
            enc.setFragmentBuffer(dotRadiiBuf, offset: 0, index: 1)
            enc.setFragmentBuffer(packedBuf, offset: 0, index: 2)
        case .chars:
            guard let charsAtlas else { throw PlayerError.textureFailed("charsAtlas") }
            let native = outW == gridWidth && outH == gridHeight
                && charsCellW == GlyphData.cellW * scale && charsCellH == GlyphData.cellH * scale
                && cols * charsCellW == outW && rows * charsCellH == outH
            enc.setRenderPipelineState(try (native ? resources.nativeCharsPSO : resources.charsPSO).get())
            enc.setFragmentBytes(&u, length: MemoryLayout<BlitUniforms>.stride, index: 0)
            enc.setFragmentBuffer(packedBuf, offset: 0, index: 2)
            enc.setFragmentTexture(charsAtlas.texture, index: 1)
        }
    }
}
