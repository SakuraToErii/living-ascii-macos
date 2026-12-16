import Foundation
import AppKit
import Metal
import QuartzCore

final class MetalWallpaperView: NSView {
    let metalLayer = CAMetalLayer()

    init(
        frame: NSRect,
        device: MTLDevice,
        backingScale: CGFloat,
        drawableWidth: Int,
        drawableHeight: Int,
        maximumDrawableCount: Int = 3
    ) {
        super.init(frame: frame)
        self.wantsLayer = true
        self.layerContentsRedrawPolicy = .never

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        updateMaximumDrawableCount(maximumDrawableCount)
        metalLayer.displaySyncEnabled = true
        metalLayer.presentsWithTransaction = false
        metalLayer.contentsScale = backingScale
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(width: max(1, drawableWidth), height: max(1, drawableHeight))
        self.layer = metalLayer
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func makeBackingLayer() -> CALayer {
        return metalLayer
    }

    func updateMaximumDrawableCount(_ count: Int) {
        let limit = max(2, min(3, count))
        if metalLayer.maximumDrawableCount != limit { metalLayer.maximumDrawableCount = limit }
    }

    func updateGeometry(frame: NSRect, backingScale: CGFloat, drawableWidth: Int, drawableHeight: Int) {
        self.frame = frame
        metalLayer.contentsScale = backingScale
        metalLayer.frame = bounds
        metalLayer.drawableSize = CGSize(width: max(1, drawableWidth), height: max(1, drawableHeight))
    }
}

final class WallpaperWindowController {
    let screenID: CGDirectDisplayID
    let window: NSWindow
    let metalView: MetalWallpaperView
    var config: RenderConfig
    var player: MetalPlayer?

    private(set) var physicalWidth: Int
    private(set) var physicalHeight: Int

    init(
        screen: NSScreen,
        device: MTLDevice,
        baseConfig: RenderConfig,
        maximumDrawableCount: Int = 3,
        overrideConfig: RenderConfig? = nil
    ) {
        self.screenID = Self.displayID(for: screen)
        let backingScale = screen.backingScaleFactor
        let cfg = overrideConfig ?? Self.makeScreenConfig(screen: screen, base: baseConfig)
        self.config = cfg
        self.physicalWidth = cfg.gridWidth
        self.physicalHeight = cfg.gridHeight

        let win = NSWindow(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
            screen: screen
        )
        // Sit 1 level above WallpaperAgent (.desktopWindow) and well below desktop icons
        win.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)) + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        win.ignoresMouseEvents = true
        win.isOpaque = true
        win.hasShadow = false
        win.backgroundColor = .black
        win.isReleasedWhenClosed = false
        win.setFrame(screen.frame, display: false)

        let view = MetalWallpaperView(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            device: device,
            backingScale: backingScale,
            drawableWidth: cfg.gridWidth,
            drawableHeight: cfg.gridHeight,
            maximumDrawableCount: maximumDrawableCount
        )
        win.contentView = view
        win.orderFrontRegardless()

        self.window = win
        self.metalView = view
    }

    func updateMaximumDrawableCount(_ count: Int) {
        metalView.updateMaximumDrawableCount(count)
    }

    func updateScreen(_ screen: NSScreen, baseConfig: RenderConfig) {
        let backingScale = screen.backingScaleFactor
        let cfg = Self.makeScreenConfig(screen: screen, base: baseConfig)
        self.config = cfg
        self.physicalWidth = cfg.gridWidth
        self.physicalHeight = cfg.gridHeight
        window.setFrame(screen.frame, display: false)
        metalView.updateGeometry(
            frame: NSRect(origin: .zero, size: screen.frame.size),
            backingScale: backingScale,
            drawableWidth: cfg.gridWidth,
            drawableHeight: cfg.gridHeight
        )
    }

    func draw(frameIndex: Int, style: GlyphStyle) {
        guard let player else { return }
        player.render(frameIndex: frameIndex, style: style, to: metalView.metalLayer)
    }

    @discardableResult
    func encodeDraw(
        frameIndex: Int,
        style: GlyphStyle,
        on commandBuffer: MTLCommandBuffer,
        regions: [MTLScissorRect] = [],
        registerCompletion: ((MetalPlayer.SurfaceUpdate) -> Void)? = nil,
        retainResources: ((MetalPlayer, CAMetalDrawable) -> Void)? = nil,
        onPresented: ((Double) -> Void)? = nil
    ) -> Bool {
        guard let player else { return false }
        return player.encodeRender(
            frameIndex: frameIndex,
            style: style,
            to: metalView.metalLayer,
            on: commandBuffer,
            regions: regions,
            registerCompletion: registerCompletion,
            retainResources: retainResources,
            onPresented: onPresented
        )
    }

    func close() {
        player = nil
        window.orderOut(nil)
        window.close()
    }

    static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber)?.uint32Value ?? 0
    }

    // Caps bake grid long edge at 3840 while preserving exact display aspect ratio
    static func makeScreenConfig(screen: NSScreen, base: RenderConfig) -> RenderConfig {
        let backing = screen.backingScaleFactor
        let physW = Double(screen.frame.width * backing)
        let physH = Double(screen.frame.height * backing)
        let maxLongEdge = 3840.0
        let longEdge = max(physW, physH)
        let down = longEdge > maxLongEdge ? (maxLongEdge / longEdge) : 1.0
        let gw = max(2, Int(((physW * down) / 2.0).rounded()) * 2)
        let gh = max(2, Int(((physH * down) / 2.0).rounded()) * 2)
        var cfg = base
        cfg.gridWidth = gw
        cfg.gridHeight = gh
        return cfg
    }
}
