import Foundation
import AppKit
import Metal
import QuartzCore
import CoreGraphics
import CoreVideo
import Darwin

private func median(_ values: [Double]) -> Double {
    guard !values.isEmpty else { return 0 }
    let s = values.sorted()
    let mid = s.count / 2
    if s.count % 2 == 0 {
        return 0.5 * (s[mid - 1] + s[mid])
    }
    return s[mid]
}

private func imagePixelStats(_ img: CGImage) -> (meanLuma: Double, stdLuma: Double) {
    let w = min(img.width, 320)
    let h = min(img.height, 180)
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let bi = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bi) else {
        return (0, 0)
    }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    var sum = 0.0
    var sumSq = 0.0
    let n = Double(w * h)
    for i in 0..<(w * h) {
        let o = i * 4
        let l = (0.2126 * Double(buf[o]) + 0.7152 * Double(buf[o + 1]) + 0.0722 * Double(buf[o + 2])) / 255.0
        sum += l
        sumSq += l * l
    }
    let mean = sum / n
    let variance = max(0.0, (sumSq / n) - mean * mean)
    return (mean, sqrt(variance))
}

private func meanAbsChannelDelta(_ a: [UInt8], _ b: [UInt8]) -> Double {
    let n = min(a.count, b.count)
    guard n >= 4 else { return 0 }
    let pixelCount = n / 4
    var sum = 0.0
    for p in 0..<pixelCount {
        let o = p * 4
        sum += abs(Double(a[o]) - Double(b[o]))
        sum += abs(Double(a[o + 1]) - Double(b[o + 1]))
        sum += abs(Double(a[o + 2]) - Double(b[o + 2]))
    }
    return sum / (Double(pixelCount * 3) * 255.0)
}

private func runSelfTest(args: [String]) -> Int32 {
    guard args.count >= 2 else {
        fputs("Usage: LivingAsciiWallpaper --self-test <imagePath> <outDir> [--width 3840 --height 2160 --scale 2 --frames 60 --effect grass|breeze --memory-only]\n", stderr)
        return 2
    }

    let imagePath = args[0]
    let outDir = args[1]
    var width = 3840
    var height = 2160
    var scale = 2
    var frames = 60
    var fps = 30
    var effect: ImageEffect = .grass
    var memoryOnly = false

    var i = 2
    while i < args.count {
        let key = args[i]
        if key == "--memory-only" {
            memoryOnly = true
            i += 1
            continue
        }
        if i + 1 < args.count {
            let val = args[i + 1]
            switch key {
            case "--width": width = Int(val) ?? width; i += 2; continue
            case "--height": height = Int(val) ?? height; i += 2; continue
            case "--scale": scale = Int(val) ?? scale; i += 2; continue
            case "--frames": frames = Int(val) ?? frames; i += 2; continue
            case "--fps": fps = Int(val) ?? fps; i += 2; continue
            case "--effect":
                guard let fx = ImageEffect(rawValue: val) else {
                    fputs("Invalid --effect '\(val)'; expected grass|breeze\n", stderr)
                    return 2
                }
                effect = fx
                i += 2
                continue
            default: break
            }
        }
        i += 1
    }

    do {
        let outDirURL = URL(fileURLWithPath: outDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outDirURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice() else {
            throw BakerError.metalInitFailed("No Metal device")
        }
        let library = try MetalBootstrap.loadLibrary(device: device)

        let loopSeconds = Float(frames) / Float(fps)
        let config = RenderConfig(
            imagePath: imagePath,
            gridWidth: width,
            gridHeight: height,
            scale: scale,
            fps: fps,
            loopSeconds: loopSeconds,
            effect: effect
        )

        let cachePath = memoryOnly ? "" : outDirURL.appendingPathComponent("selftest.lacache").path

        // 1. Run MetalBaker inside an isolated autoreleasepool so 100% of temporary GPU/CPU bake
        // resources are freed immediately before steady-state measurement!
        var breeze: BreezeLayers?
        let bakeResult: BakeResult = try autoreleasepool {
            guard let cgImg = MetalBaker.loadCGImage(at: imagePath) else {
                throw BakerError.imageLoadFailed(imagePath)
            }
            let baker = MetalBaker(device: device, library: library)
            if effect == .breeze {
                breeze = try baker.bakeBreezeCharacters(image: cgImg, config: config)
            }
            if memoryOnly {
                return try baker.bakeToMemory(cgImage: cgImg, config: config)
            } else {
                return try baker.bake(cgImage: cgImg, config: config, outputPath: cachePath)
            }
        }
        malloc_zone_pressure_relief(nil, 0)

        // Measure memory immediately after baker has been freed
        let postBakeMem = MemoryStats.current()

        // 2. Attach FrameLoopSource (InMemoryFrameLoop or CacheReader) + MetalPlayer
        let frameSource: FrameLoopSource
        if memoryOnly {
            guard let memLoop = bakeResult.memoryLoop else {
                throw BakerError.metalInitFailed("bakeToMemory returned nil memoryLoop")
            }
            frameSource = memLoop
        } else {
            frameSource = try CacheReader(path: cachePath)
        }
        let player = try MetalPlayer(
            device: device,
            library: library,
            frameSource: frameSource,
            breeze: breeze,
            gridWidth: config.gridWidth,
            gridHeight: config.gridHeight,
            scale: config.scale,
            physicalOutputWidth: config.gridWidth,
            physicalOutputHeight: config.gridHeight
        )

        let offDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: config.gridWidth,
            height: config.gridHeight,
            mipmapped: false
        )
        offDesc.storageMode = .shared
        offDesc.usage = [.renderTarget, .shaderRead]
        guard let offscreenTex = device.makeTexture(descriptor: offDesc) else {
            throw PlayerError.textureFailed("offscreenTex")
        }

        // Warm up 3 frames (1 per style) before timing steady state
        for (idx, st) in GlyphStyle.allCases.enumerated() {
            _ = try player.renderOffscreen(frameIndex: idx % frameSource.frameCount, style: st, to: offscreenTex)
        }

        let benchFrames = 150
        var gpuTimes: [Double] = []
        var decodeUploadTimes: [Double] = []
        gpuTimes.reserveCapacity(benchFrames)
        decodeUploadTimes.reserveCapacity(benchFrames)

        let styles = GlyphStyle.allCases
        for f in 0..<benchFrames {
            let st = styles[(f / 50) % styles.count]
            let (duMs, gpuMs) = try player.renderOffscreen(
                frameIndex: f % frameSource.frameCount,
                style: st,
                to: offscreenTex
            )
            decodeUploadTimes.append(duMs)
            gpuTimes.append(gpuMs)
        }

        // Measure steady-state memory right after the 150-frame run (before PNG export buffers)
        let steadyStateMem = MemoryStats.current()

        // 3. Export 3 verification PNGs (pixel, vector, chars) at frame floor(frameCount * 0.25)
        let sampleFrame = Int(floor(Double(frameSource.frameCount) * 0.25))
        var pngInfo: [String: [String: Any]] = [:]
        for st in GlyphStyle.allCases {
            try autoreleasepool {
                guard let cgImg = player.renderFrameToCGImage(
                    frameIndex: sampleFrame,
                    style: st,
                    outputWidth: config.gridWidth,
                    outputHeight: config.gridHeight,
                    reusableTarget: offscreenTex
                ) else {
                    throw PlayerError.textureFailed("renderFrameToCGImage(\(st.rawValue))")
                }
                let url = outDirURL.appendingPathComponent("\(st.rawValue).png")
                try MetalPlayer.savePNG(cgImg, to: url)
                let (meanLuma, stdLuma) = imagePixelStats(cgImg)
                guard meanLuma > 0.01 && stdLuma > 0.01 else {
                    throw PlayerError.textureFailed("Rendered \(st.rawValue).png appears blank (mean=\(meanLuma), std=\(stdLuma))")
                }
                pngInfo[st.rawValue] = [
                    "path": url.path,
                    "width": cgImg.width,
                    "height": cgImg.height,
                    "meanLuma": (meanLuma * 10000).rounded() / 10000,
                    "stdLuma": (stdLuma * 10000).rounded() / 10000,
                ]
            }
        }

        // Export t0.png, t25.png, t50.png, and t75.png in chars style for 4-phase visual inspection
        let q1Frame = frameSource.frameCount / 4
        let midFrame = frameSource.frameCount / 2
        let q3Frame = (3 * frameSource.frameCount) / 4
        for (label, frameIdx) in [("t0", 0), ("t25", q1Frame), ("t50", midFrame), ("t75", q3Frame)] {
            try autoreleasepool {
                guard let cgImg = player.renderFrameToCGImage(
                    frameIndex: frameIdx,
                    style: .chars,
                    outputWidth: config.gridWidth,
                    outputHeight: config.gridHeight,
                    reusableTarget: offscreenTex
                ) else {
                    throw PlayerError.textureFailed("renderFrameToCGImage(\(label))")
                }
                let url = outDirURL.appendingPathComponent("\(label).png")
                try MetalPlayer.savePNG(cgImg, to: url)
                let (meanLuma, stdLuma) = imagePixelStats(cgImg)
                pngInfo[label] = [
                    "path": url.path,
                    "width": cgImg.width,
                    "height": cgImg.height,
                    "meanLuma": (meanLuma * 10000).rounded() / 10000,
                    "stdLuma": (stdLuma * 10000).rounded() / 10000,
                ]
            }
        }

        // Evaluate the displayed characters, including paths that bypass the packed cell loop.
        func sampleCharacters(_ frame: Int) throws -> [UInt8] {
            _ = try player.renderOffscreen(frameIndex: frame, style: .chars, to: offscreenTex)
            let width = offscreenTex.width
            let height = offscreenTex.height
            guard let pixels = MmapBuffer<UInt32>(count: width * height) else {
                throw PlayerError.textureFailed("Self-test readback")
            }
            offscreenTex.getBytes(pixels.baseAddress, bytesPerRow: width * 4,
                                  from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            var samples = [UInt32]()
            for y in stride(from: 0, to: height, by: 9) {
                for x in stride(from: 0, to: width, by: 9) {
                    samples.append(pixels[y * width + x])
                }
            }
            return samples.withUnsafeBytes { Array($0) }
        }

        let first = try sampleCharacters(0)
        let loopSeamDelta = try meanAbsChannelDelta(sampleCharacters(frameSource.frameCount - 1), first)
        let adjacentFrameDelta = try meanAbsChannelDelta(first, sampleCharacters(1))
        let motionRangeDelta = try meanAbsChannelDelta(first, sampleCharacters(midFrame))
        let seamRatio = adjacentFrameDelta > 1e-9 ? loopSeamDelta / adjacentFrameDelta : 0.0

        malloc_zone_pressure_relief(nil, 0)

        let postRunMem = MemoryStats.current()
        frameSource.closeSource()

        let storedMB = Double(bakeResult.fileSizeBytes) / (1024.0 * 1024.0)
        let diskMB = memoryOnly ? 0.0 : storedMB
        let compressionRatio = bakeResult.fileSizeBytes > 0
            ? Double(bakeResult.rawTotalBytes) / Double(bakeResult.fileSizeBytes)
            : 1.0

        func r2(_ v: Double) -> Double { (v * 100.0).rounded() / 100.0 }
        func r3(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }
        func r5(_ v: Double) -> Double { (v * 100000.0).rounded() / 100000.0 }

        let report: [String: Any] = [
            "ok": true,
            "device": device.name,
            "config": [
                "imagePath": imagePath,
                "effect": effect.rawValue,
                "memoryOnly": memoryOnly,
                "width": config.gridWidth,
                "height": config.gridHeight,
                "scale": config.scale,
                "cols": bakeResult.cols,
                "rows": bakeResult.rows,
                "frameCount": bakeResult.frameCount,
                "fps": bakeResult.fps,
                "windDegrees": r2(bakeResult.windDegrees),
            ],
            "bake": [
                "wallMs": r2(bakeResult.bakeWallMs),
                "totalStrands": bakeResult.totalStrands,
                "keptStrands": bakeResult.keptStrands,
                "culledStrands": bakeResult.totalStrands - bakeResult.keptStrands,
                "memoryOnly": memoryOnly,
                "cachePath": cachePath,
                "cacheDiskMB": r3(diskMB),
                "breezeLayersMB": r3(Double(breeze?.allocatedBytes ?? 0) / (1024 * 1024)),
                "fileSizeMB": r3(storedMB),
                "compressionRatio": r2(compressionRatio),
            ],
            "loop": [
                "loopSeamDelta": r5(loopSeamDelta),
                "adjacentFrameDelta": r5(adjacentFrameDelta),
                "motionRangeDelta": r5(motionRangeDelta),
                "seamToAdjacentRatio": r3(seamRatio),
                "seamless": loopSeamDelta <= max(adjacentFrameDelta * 1.5, 1e-4),
            ],
            "memory": [
                "postBakePhysFootprintMB": r2(postBakeMem.physFootprintMB),
                "postBakeRssMB": r2(postBakeMem.rssMB),
                "steadyStatePhysFootprintMB": r2(steadyStateMem.physFootprintMB),
                "steadyStateRssMB": r2(steadyStateMem.rssMB),
                "postRunPhysFootprintMB": r2(postRunMem.physFootprintMB),
                "postRunRssMB": r2(postRunMem.rssMB),
            ],
            "steadyState": [
                "framesRendered": benchFrames,
                "gpuMsMedian": r3(median(gpuTimes)),
                "gpuMsMin": r3(gpuTimes.min() ?? 0),
                "gpuMsMax": r3(gpuTimes.max() ?? 0),
                "decodeUploadMsMedian": r3(median(decodeUploadTimes)),
                "decodeUploadMsMin": r3(decodeUploadTimes.min() ?? 0),
                "decodeUploadMsMax": r3(decodeUploadTimes.max() ?? 0),
            ],
            "exports": pngInfo,
            "sampleFrame": sampleFrame,
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        if let jsonStr = String(data: jsonData, encoding: .utf8) {
            print(jsonStr)
        }
        return 0
    } catch {
        let errObj: [String: Any] = ["ok": false, "error": error.localizedDescription]
        if let data = try? JSONSerialization.data(withJSONObject: errObj, options: [.prettyPrinted]),
           let str = String(data: data, encoding: .utf8) {
            fputs(str + "\n", stderr)
        } else {
            fputs("Self-test failed: \(error.localizedDescription)\n", stderr)
        }
        return 1
    }
}

// ============================================================================
// --bench-60hz: Real WindowServer + CVDisplayLink 60Hz & Foreground Isolation
// ============================================================================

private final class BenchCollector {
    private let lock = NSLock()
    private var presentedTimes: [Double] = []
    private var gpuTimesMs: [Double] = []
    private var cpuEncodeTimesMs: [Double] = []

    func reset() {
        lock.lock()
        presentedTimes.removeAll(keepingCapacity: true)
        gpuTimesMs.removeAll(keepingCapacity: true)
        cpuEncodeTimesMs.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func recordPresented(_ t: Double) {
        lock.lock()
        presentedTimes.append(t)
        lock.unlock()
    }

    func recordCompleted(gpuMs: Double, cpuEncodeMs: Double) {
        lock.lock()
        if gpuMs > 0 { gpuTimesMs.append(gpuMs) }
        if cpuEncodeMs >= 0 { cpuEncodeTimesMs.append(cpuEncodeMs) }
        lock.unlock()
    }

    func summarize(warmupFrames: Int = 10, includeMemory: Bool = false) -> [String: Any] {
        lock.lock()
        let pts = presentedTimes
        let gpus = gpuTimesMs
        let cpus = cpuEncodeTimesMs
        lock.unlock()

        var rawIntervals: [Double] = []
        if pts.count >= 2 {
            rawIntervals.reserveCapacity(pts.count - 1)
            for i in 1..<pts.count {
                let dt = (pts[i] - pts[i - 1]) * 1000.0
                if dt > 0 {
                    rawIntervals.append(dt)
                }
            }
        }

        let skip = min(warmupFrames, max(0, rawIntervals.count - 1))
        let intervals = skip < rawIntervals.count ? Array(rawIntervals[skip...]) : []
        let gpuSkip = min(warmupFrames, max(0, gpus.count - 1))
        let steadyGpu = gpuSkip < gpus.count ? Array(gpus[gpuSkip...]) : gpus
        let cpuSkip = min(warmupFrames, max(0, cpus.count - 1))
        let steadyCpu = cpuSkip < cpus.count ? Array(cpus[cpuSkip...]) : cpus

        let count = intervals.count
        let avgMs = count > 0 ? intervals.reduce(0, +) / Double(count) : 0
        let avgFps = avgMs > 0 ? 1000.0 / avgMs : 0
        let p50Ms = DisplayPacer.percentile(intervals, 0.50)
        let p99Ms = DisplayPacer.percentile(intervals, 0.99)
        let onePercentLowFps = p99Ms > 0 ? 1000.0 / p99Ms : 0
        let maxMs = intervals.max() ?? 0
        let dropped = intervals.filter { $0 > 20.0 }.count

        func r2(_ v: Double) -> Double { (v * 100.0).rounded() / 100.0 }
        func r3(_ v: Double) -> Double { (v * 1000.0).rounded() / 1000.0 }

        var dict: [String: Any] = [
            "framesPresented": count,
            "avgFps": r2(avgFps),
            "p50FrameMs": r3(p50Ms),
            "p99FrameMs": r3(p99Ms),
            "onePercentLowFps": r2(onePercentLowFps),
            "maxFrameMs": r3(maxMs),
            "droppedFrames": dropped,
            "gpuMedianMs": r3(DisplayPacer.percentile(steadyGpu, 0.50)),
            "gpuP99Ms": r3(DisplayPacer.percentile(steadyGpu, 0.99)),
            "cpuEncodeMedianMs": r3(DisplayPacer.percentile(steadyCpu, 0.50)),
        ]
        if includeMemory {
            let mem = MemoryStats.current()
            dict["physFootprintMB"] = r2(mem.physFootprintMB)
            dict["rssMB"] = r2(mem.rssMB)
        }
        return dict
    }
}

private final class ForegroundBenchView: NSView {
    let metalLayer = CAMetalLayer()

    init(frame: NSRect, device: MTLDevice, backingScale: CGFloat) {
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .never
        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.presentsWithTransaction = false
        metalLayer.contentsScale = backingScale
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(width: 1920, height: 1080)
        self.layer = metalLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer { metalLayer }
}

private final class ForegroundBenchApp {
    let window: NSWindow
    let view: ForegroundBenchView
    let commandQueue: MTLCommandQueue
    let pso: MTLRenderPipelineState
    let pacer: DisplayPacer
    let collector = BenchCollector()
    private var frameCounter: UInt32 = 0

    init(screen: NSScreen, device: MTLDevice) throws {
        guard let q = device.makeCommandQueue() else {
            throw PlayerError.pipelineFailed("foreground commandQueue")
        }
        self.commandQueue = q

        let shaderSrc = """
        #include <metal_stdlib>
        using namespace metal;
        struct FGOut { float4 pos [[position]]; float2 uv; };
        vertex FGOut fgVert(uint vid [[vertex_id]]) {
            float2 p = float2(vid == 1 ? 3.0f : -1.0f, vid == 2 ? 3.0f : -1.0f);
            FGOut o;
            o.pos = float4(p, 0.0f, 1.0f);
            o.uv = p * 0.5f + 0.5f;
            return o;
        }
        fragment half4 fgFrag(FGOut in [[stage_in]], constant float& t [[buffer(0)]]) {
            float2 uv = in.uv * 6.0f;
            float v = sin(uv.x + t) + cos(uv.y - t * 1.3f) + sin((uv.x + uv.y) * 0.7f + t * 0.8f);
            float3 col = 0.5f + 0.45f * cos(v + float3(0.0f, 2.1f, 4.2f));
            return half4(half3(col), 1.0h);
        }
        """
        let lib = try device.makeLibrary(source: shaderSrc, options: nil)
        guard let vf = lib.makeFunction(name: "fgVert"),
              let ff = lib.makeFunction(name: "fgFrag")
        else {
            throw PlayerError.pipelineFailed("foreground shader functions")
        }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        self.pso = try device.makeRenderPipelineState(descriptor: desc)

        let ptW = min(screen.frame.width * 0.5, 960)
        let ptH = min(screen.frame.height * 0.5, 540)
        let origin = NSPoint(
            x: screen.frame.origin.x + (screen.frame.width - ptW) * 0.5,
            y: screen.frame.origin.y + (screen.frame.height - ptH) * 0.5
        )
        let rect = NSRect(origin: origin, size: NSSize(width: ptW, height: ptH))
        let win = NSWindow(
            contentRect: rect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        win.level = .floating
        win.isOpaque = true
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.backgroundColor = .black
        win.isReleasedWhenClosed = false

        let v = ForegroundBenchView(frame: NSRect(origin: .zero, size: rect.size), device: device, backingScale: screen.backingScaleFactor)
        win.contentView = v
        win.orderFrontRegardless()
        self.window = win
        self.view = v

        let fgQueue = DispatchQueue(label: "com.livingascii.bench.foreground", qos: .userInteractive)
        self.pacer = DisplayPacer(renderQueue: fgQueue, maxInFlight: 3)
        self.pacer.onPresentedSample = { [weak collector] ts in
            collector?.recordPresented(ts)
        }
        self.pacer.onCompletedSample = { [weak collector] gpuMs, cpuMs in
            collector?.recordCompleted(gpuMs: gpuMs, cpuEncodeMs: cpuMs)
        }
        self.pacer.configure(loopSeconds: 1.0, frameCount: 60, displayID: WallpaperWindowController.displayID(for: screen)) { [weak self] _, onPresented, onComplete in
            guard let self else { return false }
            return self.renderOneFrame(onPresented: onPresented, onComplete: onComplete)
        }
    }

    private func renderOneFrame(
        onPresented: ((Double) -> Void)?,
        onComplete: @escaping (Double, Double, Double) -> Void
    ) -> Bool {
        autoreleasepool {
            guard let drawable = view.metalLayer.nextDrawable() else { return false }
            let t0 = CFAbsoluteTimeGetCurrent()
            guard let cmd = commandQueue.makeCommandBuffer() else { return false }
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawable.texture
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store
            guard let enc = cmd.makeRenderCommandEncoder(descriptor: rpd) else { return false }
            enc.setRenderPipelineState(pso)
            frameCounter &+= 1
            var phase = Float(frameCounter) * (1.0 / 60.0) * 2.0 * Float.pi
            enc.setFragmentBytes(&phase, length: MemoryLayout<Float>.stride, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            if let onPresented {
                drawable.addPresentedHandler { d in
                    if d.presentedTime > 0 { onPresented(d.presentedTime) }
                }
            }
            cmd.present(drawable)
            let cpuMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            cmd.addCompletedHandler { cb in
                let gpuMs = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
                onComplete(gpuMs, cpuMs, cb.gpuEndTime)
            }
            cmd.commit()
            return true
        }
    }

    func start() {
        collector.reset()
        pacer.start()
    }

    func stop() {
        pacer.stopAndDrain()
    }

    func close() {
        stop()
        window.orderOut(nil)
        window.close()
    }
}

private struct Bench60Options {
    var imagePath: String
    var width: Int = 3840
    var height: Int = 2160
    var scale: Int = 2
    var seconds: Double = 6.0
    var frames: Int = 60
    var drawables: Int = 3
    var style: GlyphStyle = .chars
    var withForeground: Bool = false
}

private final class Bench60Runner: NSObject, NSApplicationDelegate {
    private let opts: Bench60Options
    private var wallpaperController: WallpaperWindowController?
    private var wallpaperPacer: DisplayPacer?
    private var wallpaperCollector = BenchCollector()
    private var wallpaperCommandQueue: MTLCommandQueue?
    private var cacheReader: CacheReader?
    private var foregroundApp: ForegroundBenchApp?
    private var exitCode: Int32 = 0

    init(opts: Bench60Options) {
        self.opts = opts
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        do {
            try startBenchmark()
        } catch {
            failAndExit(error)
        }
    }

    private func failAndExit(_ error: Error) {
        let errObj: [String: Any] = ["ok": false, "error": error.localizedDescription]
        if let data = try? JSONSerialization.data(withJSONObject: errObj, options: [.prettyPrinted]),
           let str = String(data: data, encoding: .utf8) {
            fputs(str + "\n", stderr)
        } else {
            fputs("bench-60hz failed: \(error.localizedDescription)\n", stderr)
        }
        cleanup()
        exit(1)
    }

    private func cleanup() {
        foregroundApp?.close()
        foregroundApp = nil
        wallpaperPacer?.stopAndDrain()
        wallpaperPacer = nil
        wallpaperController?.close()
        wallpaperController = nil
        cacheReader?.closeFile()
        cacheReader = nil
    }

    private func startBenchmark() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw BakerError.metalInitFailed("No Metal device")
        }
        let library = try MetalBootstrap.loadLibrary(device: device)
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw BakerError.metalInitFailed("No active NSScreen available")
        }

        let benchDir = URL(fileURLWithPath: "/tmp/la-bench60", isDirectory: true)
        try FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)

        let fps = 60
        let loopSeconds = Float(opts.frames) / Float(fps)
        let config = RenderConfig(
            imagePath: opts.imagePath,
            gridWidth: opts.width,
            gridHeight: opts.height,
            scale: opts.scale,
            fps: fps,
            loopSeconds: loopSeconds
        )
        let cachePath = benchDir.appendingPathComponent(
            "bench_\(config.gridWidth)x\(config.gridHeight)_s\(config.scale)_f\(config.frameCount)_60fps.lacache"
        ).path

        var bakeWallMs: Double = 0
        var reusedCache = true
        if !CacheStore.isValidCache(
            at: cachePath,
            expectedCols: config.cols,
            expectedRows: config.rows,
            expectedFrames: config.frameCount,
            expectedFps: config.fps
        ) {
            reusedCache = false
            let result: BakeResult = try autoreleasepool {
                guard let cgImg = MetalBaker.loadCGImage(at: opts.imagePath) else {
                    throw BakerError.imageLoadFailed(opts.imagePath)
                }
                let baker = MetalBaker(device: device, library: library)
                return try baker.bake(cgImage: cgImg, config: config, outputPath: cachePath)
            }
            bakeWallMs = result.bakeWallMs
            malloc_zone_pressure_relief(nil, 0)
        }

        let reader = try CacheReader(path: cachePath)
        self.cacheReader = reader

        guard let wpQueue = device.makeCommandQueue() else {
            throw PlayerError.pipelineFailed("wallpaper commandQueue")
        }
        self.wallpaperCommandQueue = wpQueue

        let player = try MetalPlayer(
            device: device,
            library: library,
            cacheReader: reader,
            gridWidth: config.gridWidth,
            gridHeight: config.gridHeight,
            scale: config.scale,
            physicalOutputWidth: config.gridWidth,
            physicalOutputHeight: config.gridHeight,
            commandQueue: wpQueue
        )

        let wc = WallpaperWindowController(
            screen: screen,
            device: device,
            baseConfig: config,
            maximumDrawableCount: opts.drawables,
            overrideConfig: config
        )
        wc.player = player
        self.wallpaperController = wc

        let renderQueue = DispatchQueue(label: "com.livingascii.bench.wallpaper", qos: .userInitiated)
        let pacer = DisplayPacer(renderQueue: renderQueue, maxInFlight: 3)
        pacer.onPresentedSample = { [weak self] ts in
            self?.wallpaperCollector.recordPresented(ts)
        }
        pacer.onCompletedSample = { [weak self] gpuMs, cpuMs in
            self?.wallpaperCollector.recordCompleted(gpuMs: gpuMs, cpuEncodeMs: cpuMs)
        }
        let style = opts.style
        let displayID = WallpaperWindowController.displayID(for: screen)
        pacer.configure(
            loopSeconds: Double(config.frameCount) / Double(config.fps),
            frameCount: config.frameCount,
            displayID: displayID
        ) { [weak wc, weak wpQueue] frameIdx, onPresented, onComplete in
            guard let wc, let wpQueue, let cmd = wpQueue.makeCommandBuffer() else { return false }
            guard wc.encodeDraw(frameIndex: frameIdx, style: style, on: cmd, onPresented: onPresented) else {
                return false
            }
            let cpuMs = wc.player?.lastCpuEncodeTimeMs ?? 0
            cmd.addCompletedHandler { cb in
                let gpuMs = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
                onComplete(gpuMs, cpuMs, cb.gpuEndTime)
            }
            cmd.commit()
            return true
        }
        self.wallpaperPacer = pacer

        let baseMeta: [String: Any] = [
            "device": device.name,
            "width": config.gridWidth,
            "height": config.gridHeight,
            "scale": config.scale,
            "cols": config.cols,
            "rows": config.rows,
            "frames": config.frameCount,
            "fps": config.fps,
            "drawables": opts.drawables,
            "style": opts.style.rawValue,
            "seconds": opts.seconds,
            "reusedCache": reusedCache,
            "bakeWallMs": (bakeWallMs * 100.0).rounded() / 100.0,
        ]

        if !opts.withForeground {
            wallpaperCollector.reset()
            pacer.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + opts.seconds) { [weak self] in
                guard let self else { return }
                let wpSummary = self.wallpaperCollector.summarize(warmupFrames: 10, includeMemory: true)
                self.cleanup()
                self.emitReport(meta: baseMeta, wallpaper: wpSummary, fgAlone: nil, fgWithWallpaper: nil)
                exit(0)
            }
        } else {
            // Hide wallpaper during Phase 1 (foregroundAlone)
            wc.window.orderOut(nil)
            let fg = try ForegroundBenchApp(screen: screen, device: device)
            self.foregroundApp = fg

            // Phase 1: foregroundAlone
            fg.start()
            DispatchQueue.main.asyncAfter(deadline: .now() + opts.seconds) { [weak self] in
                guard let self else { return }
                fg.stop()
                let fgAloneSummary = fg.collector.summarize(warmupFrames: 10, includeMemory: false)

                // Brief settle before Phase 2 (foregroundWithWallpaper)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                    guard let self else { return }
                    wc.window.orderFrontRegardless()
                    self.wallpaperCollector.reset()
                    pacer.start()
                    fg.start()

                    DispatchQueue.main.asyncAfter(deadline: .now() + self.opts.seconds) { [weak self] in
                        guard let self else { return }
                        let wpSummary = self.wallpaperCollector.summarize(warmupFrames: 10, includeMemory: true)
                        fg.stop()
                        let fgWithWpSummary = fg.collector.summarize(warmupFrames: 10, includeMemory: false)
                        self.cleanup()
                        self.emitReport(
                            meta: baseMeta,
                            wallpaper: wpSummary,
                            fgAlone: fgAloneSummary,
                            fgWithWallpaper: fgWithWpSummary
                        )
                        exit(0)
                    }
                }
            }
        }
    }

    private func emitReport(
        meta: [String: Any],
        wallpaper: [String: Any],
        fgAlone: [String: Any]?,
        fgWithWallpaper: [String: Any]?
    ) {
        var report: [String: Any] = [
            "ok": true,
            "config": meta,
            "wallpaper": wallpaper,
        ]
        if let fgAlone, let fgWithWallpaper {
            report["foregroundAlone"] = fgAlone
            report["foregroundWithWallpaper"] = fgWithWallpaper
            let aloneLow = (fgAlone["onePercentLowFps"] as? Double) ?? 0
            let withLow = (fgWithWallpaper["onePercentLowFps"] as? Double) ?? 0
            let aloneP99 = (fgAlone["p99FrameMs"] as? Double) ?? 0
            let withP99 = (fgWithWallpaper["p99FrameMs"] as? Double) ?? 0
            report["foregroundDelta"] = [
                "onePercentLowDeltaFps": ((withLow - aloneLow) * 100.0).rounded() / 100.0,
                "p99DeltaMs": ((withP99 - aloneP99) * 1000.0).rounded() / 1000.0,
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
            fflush(stdout)
        }
    }
}

private func runBench60Hz(args: [String]) -> Never {
    guard let imagePath = args.first, !imagePath.hasPrefix("--") else {
        fputs("Usage: LivingAsciiWallpaper --bench-60hz <imagePath> [--width 3840 --height 2160 --scale 2 --seconds 6 --frames 60 --drawables 3 --style chars --with-foreground]\n", stderr)
        exit(2)
    }

    var opts = Bench60Options(imagePath: imagePath)
    var i = 1
    while i < args.count {
        let key = args[i]
        if key == "--with-foreground" {
            opts.withForeground = true
            i += 1
            continue
        }
        if i + 1 < args.count {
            let val = args[i + 1]
            switch key {
            case "--width": opts.width = Int(val) ?? opts.width; i += 2; continue
            case "--height": opts.height = Int(val) ?? opts.height; i += 2; continue
            case "--scale": opts.scale = Int(val) ?? opts.scale; i += 2; continue
            case "--seconds": opts.seconds = Double(val) ?? opts.seconds; i += 2; continue
            case "--frames": opts.frames = Int(val) ?? opts.frames; i += 2; continue
            case "--drawables": opts.drawables = Int(val) ?? opts.drawables; i += 2; continue
            case "--style":
                if let st = GlyphStyle(rawValue: val) { opts.style = st }
                i += 2
                continue
            default: break
            }
        }
        i += 1
    }

    let app = NSApplication.shared
    let runner = Bench60Runner(opts: opts)
    app.delegate = runner
    app.run()
    exit(0)
}

// Entry point: --self-test, --bench-60hz, or menu bar NSApplication
let cliArgs = Array(CommandLine.arguments.dropFirst())
if let idx = cliArgs.firstIndex(of: "--self-test") {
    let subArgs = Array(cliArgs[(idx + 1)...])
    exit(runSelfTest(args: subArgs))
} else if let idx = cliArgs.firstIndex(of: "--bench-60hz") {
    let subArgs = Array(cliArgs[(idx + 1)...])
    runBench60Hz(args: subArgs)
} else {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
