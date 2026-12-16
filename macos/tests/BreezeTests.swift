import CoreGraphics
import Foundation
import Metal

@main
struct BreezeTests {
    static func main() throws {
        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
        let baker = MetalBaker(device: device, library: library)
        let width = 960
        let height = 588
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        // A smooth ramp crosses several character weights without an actual edge.
        for x in 0..<width {
            context.setFillColor(gray: 0.18 + 0.65 * CGFloat(x) / CGFloat(width), alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        let image = context.makeImage()!
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = device.makeTexture(descriptor: descriptor)!
        for (scale, fps) in [(1, 60), (2, 24), (3, 30), (4, 24)] {
            let config = RenderConfig(imagePath: "", gridWidth: width, gridHeight: height,
                                      scale: scale, fps: fps, effect: .breeze)
            let layers = try baker.bakeBreezeCharacters(image: image, config: config)
            let player = try MetalPlayer(device: device, library: library, frameSource: nil, breeze: layers,
                                         gridWidth: width, gridHeight: height, scale: scale)
            func render(_ frame: Int, regions: [MTLScissorRect] = []) throws -> [UInt32] {
                _ = try player.renderOffscreen(frameIndex: frame, style: .chars, to: target, regions: regions)
                var pixels = [UInt32](repeating: 0, count: width * height)
                target.getBytes(&pixels, bytesPerRow: width * 4,
                                from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                return pixels
            }

            let first = try render(0)
            let wrapped = try render(config.frameCount)
            let middle = try render(config.frameCount / 2)
            precondition(first == wrapped && first != middle)
            let rowStart = (height / 2 / config.cellH) * config.cellH
            func intensities(_ pixels: [UInt32], column: Int) -> [Int] {
                var values: [Int] = []
                for y in rowStart..<(rowStart + config.cellH) {
                    for x in 0..<config.cellW {
                        values.append(Int((pixels[y * width + column * config.cellW + x] >> 8) & 255))
                    }
                }
                return values
            }

            func strokes(_ values: [Int]) -> Set<Int> {
                let minimum = values.min()!
                let maximum = values.max()!
                guard maximum - minimum >= 24 else { return [] }
                let threshold = (minimum + maximum) / 2
                return Set(values.indices.filter { values[$0] > threshold })
            }

            var flatBorders = 0
            var means: [Double] = []
            var strongestGlyph = 0
            let columns = width / config.cellW
            for column in 0..<columns {
                let values = intensities(first, column: column)
                means.append(Double(values.reduce(0, +)) / Double(values.count))
                strongestGlyph = max(strongestGlyph, values.max()! - values.min()!)
                // A single background colour spans the cell even on a ramp.
                if Set(values.prefix(config.cellW)).count == 1 || Set(values.suffix(config.cellW)).count == 1 {
                    flatBorders += 1
                }
            }
            precondition(flatBorders >= columns * 9 / 10)
            let region = MTLScissorRect(x: 91, y: 137, width: 563, height: 239)
            let partial = try render(0, regions: [region])
            for index in partial.indices {
                let x = index % width
                let y = index / width
                let inside = x >= region.x && x < region.x + region.width && y >= region.y && y < region.y + region.height
                precondition(partial[index] == (inside ? first[index] : middle[index]))
            }

            let maxStep = zip(means, means.dropFirst()).map { abs($0 - $1) }.max()!
            // Keep legible strokes while the averaged gradient remains continuous.
            precondition(strongestGlyph > 30 && maxStep < Double(scale * 3 + 2))

            // A stroke can jump by its entire contrast. The cell's mean should stay smooth.
            var previous = try render(config.frameCount - 1)
            var maximumMeanChange = 0.0
            var switched = 0
            for frame in 0..<fps {
                let next = try render(frame)
                for column in 0..<columns {
                    let before = intensities(previous, column: column)
                    let after = intensities(next, column: column)
                    let delta = abs(after.reduce(0, +) - before.reduce(0, +))
                    maximumMeanChange = max(maximumMeanChange, Double(delta) / Double(after.count))
                    // The bitmap font has binary coverage. Blending glyphs adds intermediate tones.
                    if scale == 1 {
                        precondition(Set(after).count <= 2)
                        if strokes(before) != strokes(after) { switched += 1 }
                    }
                }
                previous = next
            }
            if scale == 1 { precondition(switched > 0) }
            print("Scale", scale, "fps", fps, "largest cell step", maxStep, "peak mean change", maximumMeanChange)
            precondition(maximumMeanChange < 2)
        }
        try verifyGlyphCadence(device: device, library: library, baker: baker)
        try verifyCompactPlayback(device: device, library: library, baker: baker)
        try verifyFineLines(device: device, library: library, baker: baker)
        try verifyTextCoverage(device: device, library: library, baker: baker)
    }

    // A one-second hold can pass a motion check even when individual frames lag behind.
    static func verifyGlyphCadence(device: MTLDevice, library: MTLLibrary, baker: MetalBaker) throws {
        let path = CommandLine.arguments[2]
        let image = MetalBaker.loadCGImage(at: path)!
        let width = 320, height = 224
        let config = RenderConfig(imagePath: path, gridWidth: width, gridHeight: height,
                                  scale: 1, fps: 24, loopSeconds: 2, effect: .breeze)
        let reference = try baker.bakeToMemory(cgImage: image, config: config).memoryLoop!
        let layers = try baker.bakeBreezeCharacters(image: image, config: config)
        let player = try MetalPlayer(device: device, library: library, frameSource: nil, breeze: layers,
                                     gridWidth: width, gridHeight: height, scale: config.scale)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = device.makeTexture(descriptor: descriptor)!
        let masks = (GlyphData.ramp + GlyphData.charStrokes).map { Array(GlyphData.charGlyphs[$0]!.joined()) }
        let packed = MmapBuffer<UInt8>(count: reference.rawFrameBytes)!
        var pixels = [UInt32](repeating: 0, count: width * height)
        var lastGlyph = [UInt8](repeating: 0, count: config.rows * config.cols)
        for frame in 0..<config.frameCount {
            precondition(reference.decodeFrame(at: frame, into: packed.baseAddress, dstCapacity: packed.count))
            _ = try player.renderOffscreen(frameIndex: frame, style: .chars, to: target)
            target.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            var changed = 0
            for cell in lastGlyph.indices {
                let glyph = resolvedGlyph(in: packed, cell: cell)
                let mask = masks[Int(glyph)]
                let origin = cell / config.cols * config.cellH * width + cell % config.cols * config.cellW
                var ink: UInt32?
                var background: UInt32?
                for offset in mask.indices {
                    let colour = pixels[origin + offset / config.cellW * width + offset % config.cellW]
                    if mask[offset] == "#" {
                        precondition(ink == nil || ink == colour)
                        ink = colour
                    } else {
                        precondition(background == nil || background == colour)
                        background = colour
                    }
                }
                precondition(ink != nil && ink != background)
                if glyph != lastGlyph[cell] { changed += 1 }
                lastGlyph[cell] = glyph
            }
            precondition(changed > 0)
        }
        print("Matched all nonblank glyphs and their cadence on", config.frameCount, "consecutive frames")
    }

    private static func resolvedGlyph(in packed: MmapBuffer<UInt8>, cell: Int) -> UInt8 {
        let glyph = packed[cell * 8 + 3]
        if glyph != 0 { return glyph }
        switch packed[cell * 8 + 7] {
        case 0...31, 224...255: return 3
        case 96...159: return 2
        default: return 1
        }
    }

    static func verifyCompactPlayback(device: MTLDevice, library: MTLLibrary, baker: MetalBaker) throws {
        let path = CommandLine.arguments[2]
        let image = MetalBaker.loadCGImage(at: path)!
        var config = RenderConfig(imagePath: path, gridWidth: 960, gridHeight: 588,
                                  scale: 2, fps: 24, effect: .breeze)
        let low = try baker.bakeBreezeCharacters(image: image, config: config).allocatedBytes
        config.fps = 60
        let high = try baker.bakeBreezeCharacters(image: image, config: config).allocatedBytes
        let rawGlyphs = UInt64(config.cols * config.rows * config.frameCount)
        precondition(high < rawGlyphs && high * 4 < low * 5)
        print("Breeze layer bytes at 24 and 60 fps:", low, high)

        // The last colour sample wraps independently of the three playback slots.
        let width = 242, height = 170
        config = RenderConfig(imagePath: path, gridWidth: width, gridHeight: height,
                              scale: 2, fps: 60, loopSeconds: 13.0 / 6, effect: .breeze)
        let layers = try baker.bakeBreezeCharacters(image: image, config: config)
        precondition(!layers.colourSamples.isMultiple(of: 3))
        let player = try MetalPlayer(device: device, library: library, frameSource: nil, breeze: layers,
                                     gridWidth: width, gridHeight: height, scale: config.scale)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = device.makeTexture(descriptor: descriptor)!
        func render(_ frame: Int) throws -> [UInt32] {
            _ = try player.renderOffscreen(frameIndex: frame, style: .chars, to: target)
            var pixels = [UInt32](repeating: 0, count: width * height)
            target.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            return pixels
        }
        let count = config.frameCount
        let reference = try baker.bakeToMemory(cgImage: image, config: config).memoryLoop!
        let packed = MmapBuffer<UInt8>(count: reference.rawFrameBytes)!
        let glyphs = MmapBuffer<UInt8>(count: config.cols * config.rows)!
        let sequential = try (0..<count).map(render)
        precondition(sequential[0] != sequential[count - 1])
        // A coprime stride visits every frame, crossing both batch and keyframe boundaries.
        let seeks = (0..<count).map { ($0 * 47) % count }
        var previous = -1
        for frame in [count, -1, 0, 0, 47, 48, 49, 95, 96, count - 1, count + 1] + seeks {
            let index = (frame % count + count) % count
            precondition(reference.decodeFrame(at: index, into: packed.baseAddress, dstCapacity: packed.count))
            layers.glyphs.decode(index, after: previous, into: glyphs)
            previous = index
            for cell in 0..<glyphs.count {
                precondition(glyphs[cell] == resolvedGlyph(in: packed, cell: cell))
            }
            let actual = try render(frame)
            precondition(actual == sequential[index], "Seek to frame \(frame) changed pixels")
        }
        print("Matched sequential and random playback on", count, "frames at", width, "×", height)
    }

    // Two thin lines in the same cell used to merge into one background tone.
    static func verifyFineLines(device: MTLDevice, library: MTLLibrary, baker: MetalBaker) throws {
        let width = 310, height = 210
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(gray: 0.45, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let firstRow = 98
        for (offset, intensity) in [(2, CGFloat(0.90)), (10, CGFloat(0.10))] {
            context.setFillColor(gray: intensity, alpha: 1)
            context.fill(CGRect(x: 0, y: height - firstRow - offset - 2, width: width, height: 2))
        }
        let config = RenderConfig(imagePath: "", gridWidth: width, gridHeight: height,
                                  scale: 2, fps: 24, loopSeconds: 2, amp: 0, effect: .breeze)
        let layers = try baker.bakeBreezeCharacters(image: context.makeImage()!, config: config)
        let player = try MetalPlayer(device: device, library: library, frameSource: nil, breeze: layers,
                                     gridWidth: width, gridHeight: height, scale: config.scale)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let target = device.makeTexture(descriptor: descriptor)!
        var pixels = [UInt32](repeating: 0, count: width * height)
        for frame in [0, 7, config.frameCount - 1, config.frameCount] {
            _ = try player.renderOffscreen(frameIndex: frame, style: .chars, to: target)
            target.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            // Sample the same blank margin beside the glyph at each height.
            for x in stride(from: 30, to: width - 30, by: config.cellW) {
                func green(_ offset: Int) -> Int {
                    Int((pixels[(firstRow + offset) * width + x] >> 8) & 255)
                }
                precondition(green(2) > green(6) + 20 && green(6) > green(10) + 20)
            }
        }
        print("Passed bright and dark lines inside one character cell")
    }

    // A valid glyph ID alone cannot detect clipped strokes or ink matching the background.
    static func verifyTextCoverage(device: MTLDevice, library: MTLLibrary, baker: MetalBaker) throws {
        for (width, height) in [(240, 168), (242, 170)] {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            let image = context.makeImage()!
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            let target = device.makeTexture(descriptor: descriptor)!
            for scale in 1...4 {
                let config = RenderConfig(imagePath: "", gridWidth: width, gridHeight: height, scale: scale,
                                          fps: 24, loopSeconds: 1, effect: .breeze)
                let layers = try baker.bakeBreezeCharacters(image: image, config: config)
                let breeze = try MetalPlayer(device: device, library: library, frameSource: nil, breeze: layers,
                                             gridWidth: width, gridHeight: height, scale: scale)
                // Old packed loops can contain spaces with black ink and black backgrounds.
                let builder = InMemoryLoopBuilder(cols: config.cols, rows: config.rows, frameCount: 1,
                                                  fps: 24, preferZeroCopyRaw: true)
                let blank = [UInt8](repeating: 0, count: config.cols * config.rows * 8)
                try builder.writeFrame(index: 0, rawBytes: blank)
                let cached = try MetalPlayer(device: device, library: library, frameSource: builder.finish(),
                                             gridWidth: width, gridHeight: height, scale: scale)
                let columns = width / config.cellW, rows = height / config.cellH
                var pixels = [UInt32](repeating: 0, count: width * height)
                for player in [breeze, cached] {
                    _ = try player.renderOffscreen(frameIndex: 0, style: .chars, to: target)
                    target.getBytes(&pixels, bytesPerRow: width * 4,
                                    from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                    var minimum = [Int](repeating: 255, count: rows * columns)
                    var maximum = [Int](repeating: 0, count: rows * columns)
                    for y in 0..<height {
                        for x in 0..<width {
                            let column = (2 * x + 1) * columns / (2 * width)
                            let row = (2 * y + 1) * rows / (2 * height)
                            let index = row * columns + column
                            let green = Int((pixels[y * width + x] >> 8) & 255)
                            minimum[index] = min(minimum[index], green)
                            maximum[index] = max(maximum[index], green)
                        }
                    }
                    precondition(minimum.indices.allSatisfy { maximum[$0] - minimum[$0] >= 8 })
                }
            }
            print("Passed black, white and cached blank coverage at", width, height)
        }
    }
}
