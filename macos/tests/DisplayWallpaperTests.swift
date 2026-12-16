import AppKit
import Metal

@main
struct DisplayWallpaperTests {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
        precondition(CacheStore.cacheDirectory.resolvingSymlinksInPath().path.hasPrefix(root.path + "/"))
        let black = root.appendingPathComponent("black.png")
        let white = root.appendingPathComponent("white.png")
        let context = CGContext(data: nil, width: 320, height: 224, bitsPerComponent: 8, bytesPerRow: 320 * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        for (url, shade) in [(black, CGFloat(0)), (white, CGFloat(1))] {
            context.setFillColor(gray: shade, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 224))
            try MetalPlayer.savePNG(context.makeImage()!, to: url)
        }

        let suite = "test.wallpapers.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(black.path, forKey: "la.imagePath")
        var selection = DisplayWallpapers(defaults: defaults, bundledPath: white.path)
        precondition(selection.imagePath(for: "primary") == black.path)
        selection.select(white.path, for: "portrait")
        selection.select(black.path, for: "disconnected")
        selection.save(to: defaults)
        selection = DisplayWallpapers(defaults: defaults, bundledPath: white.path)
        precondition(["portrait", "primary"].map(selection.imagePath) == [white.path, black.path])
        selection.select(nil, for: "portrait")
        precondition(selection.imagePath(for: "portrait") == black.path)
        selection.select(black.path, for: "portrait")
        selection.applyToConnected(white.path, keys: ["primary", "portrait"])
        selection.save(to: defaults)
        selection = DisplayWallpapers(defaults: defaults, bundledPath: black.path)
        precondition(["portrait", "primary", "disconnected"].map(selection.imagePath) == [white.path, white.path, black.path])
        print("Passed legacy preferences, reordered displays, rejoining and disconnected display retention")

        let device = MTLCreateSystemDefaultDevice()!
        let library = try device.makeLibrary(URL: URL(fileURLWithPath: CommandLine.arguments[1]))
        let primary = RenderConfig(imagePath: black.path, gridWidth: 320, gridHeight: 224,
                                   scale: 2, fps: 24, loopSeconds: 1, effect: .breeze)
        var other = primary
        other.imagePath = white.path
        var portrait = other
        portrait.gridWidth = 224
        portrait.gridHeight = 320
        var unavailable = primary
        unavailable.imagePath = root.appendingPathComponent("missing.png").path

        for (style, memoryOnly) in [(GlyphStyle.chars, true), (.pixel, true), (.pixel, false)] {
            func prepare(_ configs: [RenderConfig], _ previous: [WallpaperLoop]) throws -> [RenderConfig: WallpaperLoop] {
                try WallpaperLoop.prepare(configs: configs, fallbackPaths: [black.path], style: style,
                                          zeroDiskMode: memoryOnly, reusing: previous, device: device, library: library,
                                          progress: { _ in }, shouldCancel: { false })
            }

            let initial = try prepare([primary, primary], [])
            let first = initial[primary]!
            let changed = try prepare([other, primary, portrait, unavailable], [first])
            precondition(changed[primary] === first && changed[unavailable] === first)
            precondition(changed[other] !== first && changed[portrait] !== changed[other])
            let reconnected = try prepare([portrait, primary], Array(changed.values))
            precondition(reconnected[primary] === first && reconnected[portrait] === changed[portrait])
            if memoryOnly {
                precondition(!FileManager.default.fileExists(atPath: CacheStore.cacheDirectory.path))
            } else {
                precondition(changed[other]!.diskPath != first.diskPath)
                precondition(FileManager.default.fileExists(atPath: first.diskPath!))
            }

            // A single decoded image used for every configuration produces the wrong pixels on one display.
            let rendered = memoryOnly ? changed : try prepare([primary, other, portrait], [])
            for config in [primary, other, portrait] {
                let source = rendered[config]!
                let width = config.gridWidth, height = config.gridHeight
                let player = try MetalPlayer(device: device, library: library, frameSource: source.frameSource,
                                             breeze: source.breeze, gridWidth: width, gridHeight: height, scale: config.scale)
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
                descriptor.storageMode = .shared
                descriptor.usage = .renderTarget
                let target = device.makeTexture(descriptor: descriptor)!
                _ = try player.renderOffscreen(frameIndex: 7, style: style, to: target)
                var pixels = [UInt32](repeating: 0, count: width * height)
                target.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
                let green = pixels.reduce(0) { $0 + Int(($1 >> 8) & 255) } / pixels.count
                precondition(config == primary ? green < 30 : green > 100)
            }
            print("Passed distinct images, shared loop reuse, fallback, orientation and rendered pixels", style, memoryOnly)
        }
    }
}
