import AppKit
import Metal

@main
struct VisibleAreaTests {
    static func main() throws {
        let display = CGRect(x: -640, y: -72, width: 640, height: 360)
        let hidden = [CGRect(x: -580, y: 100, width: 280, height: 160),
                      CGRect(x: -380, y: -120, width: 410, height: 300)]
        let width = 960, height = 540
        let regions = VisibleArea.regions(display: display, width: width, height: height, hidden: hidden)
        precondition(VisibleArea.regions(display: display, width: width, height: height, hidden: []).isEmpty)
        let outside = CGRect(x: 30, y: 40, width: 400, height: 200)
        precondition(VisibleArea.regions(display: display, width: width, height: height, hidden: [outside]).isEmpty)
        var visited = [Bool](repeating: false, count: width * height)
        for region in regions {
            precondition(region.width > 0 && region.height > 0)
            precondition(region.x + region.width <= width && region.y + region.height <= height)
            for y in region.y..<(region.y + region.height) {
                for x in region.x..<(region.x + region.width) {
                    precondition(!visited[y * width + x])
                    visited[y * width + x] = true
                }
            }
        }
        let firstCut = CGRect(x: 92, y: 44, width: 416, height: 236)
        let secondCut = CGRect(x: 392, y: 164, width: 566, height: 374)
        for index in visited.indices {
            let point = CGPoint(x: index % width, y: index / width)
            let covered = firstCut.contains(point) || secondCut.contains(point)
            precondition(visited[index] == !covered)
        }

        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
        let configuration = RenderConfig(imagePath: "", gridWidth: width, gridHeight: height, scale: 2)
        for direct in [true, false] {
            let builder = InMemoryLoopBuilder(cols: configuration.cols, rows: configuration.rows,
                                              frameCount: 3, fps: 60, preferZeroCopyRaw: direct)
            for frame in 0..<3 {
                var cells = [UInt8](repeating: 0, count: configuration.cols * configuration.rows * 8)
                for offset in stride(from: 0, to: cells.count, by: 8) {
                    for channel in 0..<8 {
                        cells[offset + channel] = UInt8(truncatingIfNeeded: offset + frame * 70 + channel * 13)
                    }
                    cells[offset + 3] = UInt8((offset / 8 + frame) % GlyphData.glyphCount)
                }
                try builder.writeFrame(index: frame, rawBytes: cells)
            }
            let player = try MetalPlayer(device: device, library: library, frameSource: builder.finish(),
                                         gridWidth: width, gridHeight: height, scale: configuration.scale)
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
            descriptor.usage = .renderTarget
            descriptor.storageMode = .shared
            let texture = device.makeTexture(descriptor: descriptor)!
            for style in GlyphStyle.allCases {
                func render(_ frame: Int, _ clip: [MTLScissorRect] = []) throws -> [UInt32] {
                    _ = try player.renderOffscreen(frameIndex: frame, style: style, to: texture, regions: clip)
                    var pixels = [UInt32](repeating: 0, count: width * height)
                    texture.getBytes(&pixels, bytesPerRow: width * 4,
                                     from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                    return pixels
                }
                let next = try render(1)
                let prior = try render(0)
                let partial = try render(1, regions)
                precondition(next != prior)
                for index in visited.indices {
                    precondition(partial[index] == (visited[index] ? next[index] : prior[index]))
                }
                let exposed = try render(1)
                precondition(exposed == next)
                print("Passed", style, "direct", direct, "pixels", visited.count)
            }
        }
    }
}
