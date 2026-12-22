import Foundation
import Metal
import CoreGraphics
import CoreText
import AppKit

enum GlyphData {
    static let cellW = 5
    static let cellH = 7
    static let ramp: [Character] = Array(" .:-+=o*#@")
    static let glyphCount = 42 // 10 ramp + 32 strokes
    static let strokeOffset = 10

    // Top-down 5×7 bitmaps for ramp glyphs (exact match to src/font5x7.js)
    static let rampGlyphs: [Character: [String]] = [
        " ": [".....", ".....", ".....", ".....", ".....", ".....", "....."],
        ".": [".....", ".....", ".....", ".....", ".....", "..#..", "....."],
        ":": [".....", ".....", "..#..", ".....", ".....", "..#..", "....."],
        "-": [".....", ".....", ".....", ".###.", ".....", ".....", "....."],
        "+": [".....", ".....", "..#..", ".###.", "..#..", ".....", "....."],
        "=": [".....", ".....", ".###.", ".....", ".###.", ".....", "....."],
        "o": [".....", ".....", "..##.", ".#..#", ".#..#", "..##.", "....."],
        "*": [".....", "..#..", "#.#.#", ".###.", "#.#.#", "..#..", "....."],
        "#": [".....", ".#.#.", "#####", ".#.#.", "#####", ".#.#.", "....."],
        "@": ["..##.", ".#..#", ".#.##", ".#.##", ".#...", "..###", "....."],
    ]

    // Precomputed 32 stroke glyphs (4 weights × 8 angles, rows bottom-up, exact match to src/font5x7.js)
    static let strokes: [[String]] = [
        [".....", ".....", ".....", "###..", ".....", ".....", "....."],
        [".....", ".....", ".....", "###..", ".....", ".....", "....."],
        [".....", ".....", "#....", ".#...", "..#..", ".....", "....."],
        [".....", ".....", ".#...", ".#...", ".#...", ".....", "....."],
        [".....", ".....", ".#...", ".#...", ".#...", ".....", "....."],
        [".....", ".....", ".#...", ".#...", ".#...", ".....", "....."],
        [".....", ".....", "..#..", ".#...", "#....", ".....", "....."],
        [".....", ".....", ".....", "###..", ".....", ".....", "....."],
        [".....", ".....", ".....", "####.", ".....", ".....", "....."],
        [".....", ".....", "#....", "###..", "..##.", ".....", "....."],
        [".....", ".....", "##...", "###..", ".##..", ".....", "....."],
        [".....", "#....", ".#...", ".#...", ".#...", "..#..", "..#.."],
        [".....", ".#...", ".#...", ".#...", ".#...", ".#...", ".#..."],
        [".....", "..#..", ".#...", ".#...", ".#...", "#....", "#...."],
        [".....", ".....", ".##..", "###..", "##...", ".....", "....."],
        [".....", ".....", "..##.", "###..", "#....", ".....", "....."],
        [".....", ".....", "###..", "####.", "###..", ".....", "....."],
        [".....", ".....", "##...", "####.", ".###.", "...#.", "....."],
        [".....", "#....", "##...", "###..", ".###.", "..#..", "....."],
        [".....", "##...", "##...", ".#...", ".##..", ".##..", "..#.."],
        [".....", ".#...", "###..", "###..", "###..", ".#...", "....."],
        [".....", ".##..", ".##..", ".#...", "##...", "##...", "#...."],
        [".....", "..#..", ".###.", "###..", "##...", "#....", "....."],
        [".....", "...#.", ".###.", "####.", "##...", ".....", "....."],
        [".....", ".....", "####.", "####.", "####.", ".....", "....."],
        [".....", "#....", "###..", "####.", "####.", "..##.", "....."],
        [".....", "##...", "###..", "####.", "####.", ".##..", "....."],
        [".....", "##...", "##...", "###..", ".##..", ".###.", "..##."],
        [".....", "###..", "###..", "###..", "###..", "###..", "....."],
        [".....", ".###.", ".##..", "###..", "##...", "##...", "##..."],
        [".....", ".##..", "####.", "####.", "###..", "##...", "....."],
        [".....", "..##.", "####.", "####.", "###..", "#....", "....."],
    ]

    // Directional classic ASCII characters: 4 weights × 8 angles (exact match to src/font5x7.js)
    static let charStrokes: [Character] = [
        "-", "~", "/", "i", "|", "!", "\\", "_",
        "=", "r", "7", "f", "l", "t", "v", "c",
        "z", "s", "y", "J", "I", "L", "k", "x",
        "W", "%", "Z", "H", "M", "N", "X", "&",
    ]

    // Crisp 5×7 pixel bitmaps (top-down) for directional ASCII characters at 1× scale
    static let charGlyphs: [Character: [String]] = {
        var map = rampGlyphs
        let extras: [Character: [String]] = [
            "~": [".....", ".....", ".#.#.", "#.#..", ".....", ".....", "....."],
            "/": [".....", "...#.", "..#..", ".#...", "#....", ".....", "....."],
            "i": ["..#..", ".....", "..#..", "..#..", "..#..", "..#..", "....."],
            "|": ["..#..", "..#..", "..#..", "..#..", "..#..", "..#..", "....."],
            "!": ["..#..", "..#..", "..#..", "..#..", ".....", "..#..", "....."],
            "\\": [".....", "#....", ".#...", "..#..", "...#.", ".....", "....."],
            "_": [".....", ".....", ".....", ".....", ".....", "####.", "....."],
            "r": [".....", ".....", ".#.#.", ".##..", ".#...", ".#...", "....."],
            "7": ["####.", "...#.", "..#..", ".#...", ".#...", ".#...", "....."],
            "f": ["..##.", ".#...", "###..", ".#...", ".#...", ".#...", "....."],
            "l": [".#...", "..#..", "..#..", "..#..", "..#..", "..##.", "....."],
            "t": [".#...", "###..", ".#...", ".#...", ".#...", "..##.", "....."],
            "v": [".....", ".....", "#..#.", "#..#.", ".##..", ".##..", "....."],
            "c": [".....", ".....", ".###.", "#....", "#....", ".###.", "....."],
            "z": [".....", ".....", "####.", "..#..", ".#...", "####.", "....."],
            "s": [".....", ".....", ".###.", "#....", ".##..", "###..", "....."],
            "y": [".....", ".....", "#..#.", "#..#.", ".###.", "..#..", ".#..."],
            "J": ["..##.", "...#.", "...#.", "...#.", "#..#.", ".##..", "....."],
            "I": [".###.", "..#..", "..#..", "..#..", "..#..", ".###.", "....."],
            "L": ["#....", "#....", "#....", "#....", "#....", "####.", "....."],
            "k": ["#....", "#..#.", "#.#..", "##...", "#.#..", "#..#.", "....."],
            "x": [".....", ".....", "#..#.", ".##..", ".##..", "#..#.", "....."],
            "W": ["#...#", "#...#", "#.#.#", "#.#.#", "##.##", "#...#", "....."],
            "%": ["##.#.", "##.#.", "..#..", ".#...", "#.##.", "#.##.", "....."],
            "Z": ["####.", "...#.", "..#..", ".#...", "#....", "####.", "....."],
            "H": ["#..#.", "#..#.", "####.", "#..#.", "#..#.", "#..#.", "....."],
            "M": ["#...#", "##.##", "#.#.#", "#...#", "#...#", "#...#", "....."],
            "N": ["#..#.", "##.#.", "####.", "#.##.", "#..#.", "#..#.", "....."],
            "X": ["#..#.", "#..#.", ".##..", ".##..", "#..#.", "#..#.", "....."],
            "&": [".##..", "#..#.", ".##..", "#.#..", "#..#.", ".##.#", "....."],
        ]
        for (k, v) in extras { map[k] = v }
        return map
    }()

    // All 42 pixel-mode glyphs in bottom-up row order (matching src/ascii.js buildAtlas())
    static let allPixelGlyphsBottomUp: [[String]] = {
        var result: [[String]] = []
        result.reserveCapacity(glyphCount)
        for ch in ramp {
            result.append((rampGlyphs[ch] ?? rampGlyphs[" "]!).reversed())
        }
        for stroke in strokes {
            result.append(stroke)
        }
        return result
    }()

    // Exact per-glyph coverage fractions (42 elements)
    static let covers: [Float] = {
        let denom = Float(cellW * cellH)
        return allPixelGlyphsBottomUp.map { rows in
            var lit = 0
            for r in rows {
                for c in r where c == "#" { lit += 1 }
            }
            return Float(lit) / denom
        }
    }()

    // Exact dot radii for vector mode ramp glyphs (10 elements)
    static let dotRadii: [Float] = {
        let area = Float(cellW * cellH)
        return (0..<ramp.count).map { i in
            let f = covers[i]
            return f > 0 ? sqrt((f * area) / Float.pi) : 0
        }
    }()

    // Build 5*42 × 7 r8Unorm pixel atlas (bottom-up rows matching src/ascii.js)
    static func buildPixelAtlas(device: MTLDevice) -> MTLTexture? {
        let width = cellW * glyphCount
        let height = cellH
        var pixels = [UInt8](repeating: 0, count: width * height)

        for (gi, rows) in allPixelGlyphsBottomUp.enumerated() {
            for y in 0..<cellH {
                let rowChars = Array(rows[y])
                for x in 0..<cellW {
                    if rowChars[x] == "#" {
                        pixels[y * width + gi * cellW + x] = 255
                    }
                }
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width
        )
        return tex
    }

    // Build (atlasCellW * 42) × atlasCellH r8Unorm chars atlas (bottom-up rows).
    // At scale == 1 && pixelMultiplier == 1, uses exact crisp 5×7 CHAR_G bitmaps.
    // Otherwise renders crisp CoreText Menlo characters at physical pixel resolution.
    static func buildCharsAtlas(
        device: MTLDevice,
        scale: Int,
        physicalCellW: Int? = nil,
        physicalCellH: Int? = nil
    ) -> (texture: MTLTexture, cellW: Int, cellH: Int, isBitmap: Bool)? {
        let chars = ramp + charStrokes
        let clampedScale = max(1, min(4, scale))

        if clampedScale == 1 && (physicalCellW == nil || physicalCellW! <= cellW) {
            let cw = cellW
            let ch = cellH
            let width = cw * chars.count
            var pixels = [UInt8](repeating: 0, count: width * ch)
            for (gi, c) in chars.enumerated() {
                let rows = Array((charGlyphs[c] ?? rampGlyphs[" "]!).reversed())
                for y in 0..<ch {
                    let rowChars = Array(rows[y])
                    for x in 0..<cw {
                        if rowChars[x] == "#" {
                            pixels[y * width + gi * cw + x] = 255
                        }
                    }
                }
            }
            guard let tex = makeR8Texture(device: device, width: width, height: ch, pixels: pixels) else { return nil }
            return (tex, cw, ch, true)
        }

        let cw = max(cellW * clampedScale, physicalCellW ?? (cellW * clampedScale))
        let ch = max(cellH * clampedScale, physicalCellH ?? (cellH * clampedScale))
        let width = cw * chars.count
        var cgPixels = [UInt8](repeating: 0, count: width * ch)

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &cgPixels,
            width: width,
            height: ch,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.setFillColor(gray: 0.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: ch))
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(false)
        ctx.setShouldSmoothFonts(false)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)

        let fontPx = round(CGFloat(ch) * 0.9)
        let fontRegular = CTFontCreateWithName("Menlo-Regular" as CFString, fontPx, nil)
        let fontBold = CTFontCreateWithName("Menlo-Bold" as CFString, fontPx, nil)
        let whiteColor = CGColor(gray: 1.0, alpha: 1.0)

        for (gi, chChar) in chars.enumerated() {
            let isBold = gi >= strokeOffset + 24
            let isSemibold = gi >= strokeOffset + 16 && !isBold
            let font = isBold ? fontBold : fontRegular

            var attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): whiteColor,
            ]
            if isSemibold {
                // Negative stroke width in CoreText fills AND strokes for genuine 600 weight in Menlo
                attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = NSNumber(value: -3.5)
                attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = whiteColor
            }

            let attrStr = NSAttributedString(string: String(chChar), attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let typoBounds = CTLineGetBoundsWithOptions(line, [])
            let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

            // Match Canvas textAlign='center', textBaseline='middle' at y = cellH * 0.54 (top-down)
            // In CG Y-up coordinates, visual center y = ch * (1.0 - 0.54) = ch * 0.46.
            let cellLeft = CGFloat(gi * cw)
            let drawX = cellLeft + (CGFloat(cw) - typoBounds.width) * 0.5 - typoBounds.origin.x
            let ascent = CTFontGetAscent(font)
            let descent = CTFontGetDescent(font)
            // Center cap/em box around y = ch * 0.46
            var baselineY = CGFloat(ch) * 0.46 - (ascent - descent) * 0.5
            if !glyphBounds.isEmpty && glyphBounds.height > 0 {
                // Ensure tall glyphs stay inside cell bounds without clipping top/bottom
                let topEdge = baselineY + glyphBounds.maxY
                let bottomEdge = baselineY + glyphBounds.minY
                if topEdge > CGFloat(ch) - 0.5 {
                    baselineY -= (topEdge - (CGFloat(ch) - 0.5))
                } else if bottomEdge < 0.5 {
                    baselineY += (0.5 - bottomEdge)
                }
            }

            ctx.saveGState()
            ctx.clip(to: CGRect(x: cellLeft, y: 0, width: CGFloat(cw), height: CGFloat(ch)))
            ctx.textPosition = CGPoint(x: drawX, y: baselineY)
            CTLineDraw(line, ctx)
            ctx.restoreGState()
        }

        // Flip rows from CGBitmapContext top-down memory into bottom-up atlas rows (matching src/ascii.js)
        var bottomUp = [UInt8](repeating: 0, count: width * ch)
        for y in 0..<ch {
            let srcOff = (ch - 1 - y) * width
            let dstOff = y * width
            bottomUp.replaceSubrange(dstOff..<(dstOff + width), with: cgPixels[srcOff..<(srcOff + width)])
        }

        guard let tex = makeR8Texture(device: device, width: width, height: ch, pixels: bottomUp) else { return nil }
        return (tex, cw, ch, false)
    }

    // A unit stroke reaches the ink colour. The signed background balances the actual
    // Menlo coverage so changing letters preserves the average colour of a cell.
    struct BreezeAtlas {
        let texture: MTLTexture
        let templates: [Float16]
    }

    static func buildBreezeAtlas(device: MTLDevice, scale: Int) -> BreezeAtlas? {
        guard let atlas = buildCharsAtlas(device: device, scale: scale) else { return nil }
        let width = atlas.texture.width
        let height = atlas.cellH
        let region = MTLRegionMake2D(0, 0, width, height)
        var pixels = [UInt8](repeating: 0, count: width * height)
        atlas.texture.getBytes(&pixels, bytesPerRow: width, from: region, mipmapLevel: 0)
        var balanced = [Int8](repeating: 0, count: pixels.count)
        for index in 0..<glyphCount {
            var sum = 0
            let left = index * atlas.cellW
            for y in 0..<height {
                for x in left..<(left + atlas.cellW) { sum += Int(pixels[y * width + x]) }
            }
            let average = Float(sum) / Float(atlas.cellW * height)
            let gain = 127 / max(average, 255 - average)
            for y in 0..<height {
                for x in left..<(left + atlas.cellW) {
                    let position = y * width + x
                    balanced[position] = Int8(((Float(pixels[position]) - average) * gain).rounded())
                }
            }
        }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Snorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.replace(region: region, mipmapLevel: 0, withBytes: balanced, bytesPerRow: width)
        // Match the actual font at this scale against the baker's top-down 5×7 samples.
        // Center and normalize each template so contrast and stroke area do not bias the fit.
        var templates = [Float16]()
        templates.reserveCapacity(glyphCount * cellW * cellH)
        for glyph in 0..<glyphCount {
            var samples = [Float]()
            for y in 0..<cellH {
                for x in 0..<cellW {
                    let left = glyph * atlas.cellW + x * scale
                    let bottom = height - (y + 1) * scale
                    var sum = 0
                    for row in bottom..<(bottom + scale) {
                        for col in left..<(left + scale) { sum += Int(balanced[row * width + col]) }
                    }
                    samples.append(Float(sum) / Float(scale * scale * 127))
                }
            }
            let mean = samples.reduce(0, +) / Float(samples.count)
            let centered = samples.map { $0 - mean }
            let norm = sqrt(centered.reduce(0) { $0 + $1 * $1 })
            templates += centered.map { norm > 0 ? Float16($0 / norm) : 0 }
        }
        return BreezeAtlas(texture: texture, templates: templates)
    }

    private static func makeR8Texture(device: MTLDevice, width: Int, height: Int, pixels: [UInt8]) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.replace(
            region: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0,
            withBytes: pixels,
            bytesPerRow: width
        )
        return tex
    }
}
