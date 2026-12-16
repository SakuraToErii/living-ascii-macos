import CryptoKit
import Foundation
import Metal

@main
struct PlaybackHashes {
    static func main() throws {
        let arguments = CommandLine.arguments
        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(URL: URL(fileURLWithPath: arguments[1]))
        let cache = try CacheReader(path: arguments[2])
        let width = Int(arguments[3])!
        let height = Int(arguments[4])!
        let scale = Int(arguments[5])!
        let builder = InMemoryLoopBuilder(cols: cache.cols, rows: cache.rows, frameCount: cache.frameCount,
                                          fps: cache.fps, preferZeroCopyRaw: true)
        let cells = MmapBuffer<UInt8>(count: cache.rawFrameBytes)!
        for frame in 0..<cache.frameCount {
            guard cache.decodeFrame(at: frame, into: cells.baseAddress, dstCapacity: cells.count) else {
                throw CacheError.decompressionFailed(frame)
            }
            try builder.writeFrame(index: frame, rawBytes: cells.baseAddress)
        }
        let memory = builder.finish()
        precondition(memory.isDirectInterleaved && cache.frameCount > 0)
        let sources: [FrameLoopSource] = [cache, memory]
        for source in sources {
            let player = try MetalPlayer(device: device, library: library, frameSource: source,
                                         gridWidth: width, gridHeight: height, scale: scale)
            for (outputWidth, outputHeight) in [(width, height), (width / 2, height / 2)] {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: outputWidth, height: outputHeight, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = .renderTarget
                let texture = device.makeTexture(descriptor: descriptor)!
                var bytes = [UInt8](repeating: 0, count: outputWidth * outputHeight * 4)
                for style in GlyphStyle.allCases {
                    let count = style == .chars && width == outputWidth ? source.frameCount : 1
                    for frame in 0..<count {
                        _ = try player.renderOffscreen(frameIndex: frame, style: style, to: texture)
                        texture.getBytes(&bytes, bytesPerRow: outputWidth * 4,
                                         from: MTLRegionMake2D(0, 0, outputWidth, outputHeight), mipmapLevel: 0)
                        print(source.isInMemory, outputWidth, outputHeight, style, frame, SHA256.hash(data: bytes))
                    }
                }
            }
        }
    }
}
