import Foundation
import AppKit
import Metal
import QuartzCore

enum MetalBootstrap {
    static func loadLibrary(device: MTLDevice) throws -> MTLLibrary {
        if let url = Bundle.main.url(forResource: "default", withExtension: "metallib") {
            return try device.makeLibrary(URL: url)
        }
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let fallbackURL = exeURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("default.metallib")
        if FileManager.default.fileExists(atPath: fallbackURL.path) {
            return try device.makeLibrary(URL: fallbackURL)
        }
        if let lib = device.makeDefaultLibrary() {
            return lib
        }
        throw BakerError.metalInitFailed("Could not locate default.metallib")
    }

    static func bundledGrassPath() -> String? {
        if let p = Bundle.main.path(forResource: "grass", ofType: "png") {
            return p
        }
        let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let fallback = exeURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Resources")
            .appendingPathComponent("grass.png")
            .path
        return FileManager.default.fileExists(atPath: fallback) ? fallback : nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var device: MTLDevice!
    private var library: MTLLibrary!
    private var sharedCommandQueue: MTLCommandQueue!
    private var sharedResources: MetalSharedResources!

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private let statusLineItem = NSMenuItem(title: "初始化中…", action: nil, keyEquivalent: "")
    private let wallpaperMenu = WallpaperMenu(defaults: .standard, bundledPath: MetalBootstrap.bundledGrassPath() ?? "")
    private let pauseResumeItem = NSMenuItem(title: "暂停", action: #selector(toggleUserPause), keyEquivalent: "")
    private let autoPauseItem = NSMenuItem(title: "桌面被遮挡时自动暂停", action: #selector(toggleAutoPauseCovered), keyEquivalent: "")
    private let lowPowerItem = NSMenuItem(title: "低电量模式自动暂停", action: #selector(togglePauseLowPower), keyEquivalent: "")
    private let zeroDiskModeItem = NSMenuItem(title: "零写盘纯内存模式（保护硬盘）", action: #selector(toggleZeroDiskMode), keyEquivalent: "")
    private let clearDiskCacheItem = NSMenuItem(title: "清理磁盘缓存（已清空）", action: #selector(clearDiskCache), keyEquivalent: "")
    private var styleItems: [GlyphStyle: NSMenuItem] = [:]
    private var effectItems: [ImageEffect: NSMenuItem] = [:]
    private var scaleItems: [Int: NSMenuItem] = [:]
    private var fpsItems: [Int: NSMenuItem] = [:]

    private let occlusionMonitor = OcclusionMonitor()
    private var windowControllers: [WallpaperWindowController] = []
    private var activeLoops: [CGDirectDisplayID: WallpaperLoop] = [:]

    // Persisted user settings
    private var style: GlyphStyle = .chars
    private var imageEffect: ImageEffect = .grass
    private var scale: Int = 2
    private var fps: Int = 60
    private var autoPauseCovered: Bool = true
    private var pauseLowPower: Bool = true
    private var zeroDiskMode: Bool = true

    // Runtime state (main thread owns UI/config; renderQueue exclusively owns render* mirrors)
    private var engineState: EngineState = .idle
    private var systemPauseReasons: Set<PauseReason> = []
    private var userPaused: Bool = false
    private var lastReportedBakePct: Int = -1

    // Run steady-state VSync encodes on Apple Silicon Efficiency Cores (.utility):
    // with zero-copy GPU RAM playback, CPU work is ~0.02 ms/frame, avoiding P-core energy wakeups.
    private let renderQueue = DispatchQueue(label: "com.livingascii.render", qos: .utility)
    private var drawableCount: Int { fps <= 30 ? 2 : 3 }
    private lazy var displayPacer = DisplayPacer(renderQueue: renderQueue, maxInFlight: drawableCount)
    private var renderControllers: [WallpaperWindowController] = []
    private var renderStyle: GlyphStyle = .chars
    private var renderCoveredDisplayIDs: Set<CGDirectDisplayID> = []
    private var renderRegions: [CGDirectDisplayID: [MTLScissorRect]] = [:]
    private var renderCurrentFrame: Int = 0
    private var renderFrameCount: Int = 1

    // Background bake coordination
    private let bakeQueue = DispatchQueue(label: "com.livingascii.bake", qos: .utility)
    private let cancelLock = NSLock()
    private var bakeGeneration: UInt64 = 0

    private var activePauseReasons: Set<PauseReason> {
        var s = systemPauseReasons
        if userPaused { s.insert(.userPaused) }
        return s
    }

    private var isPaused: Bool { !activePauseReasons.isEmpty }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        guard let dev = MTLCreateSystemDefaultDevice() else {
            showFatalAlert("当前 Mac 不支持 Metal。")
            NSApp.terminate(nil)
            return
        }
        self.device = dev
        guard let queue = dev.makeCommandQueue() else {
            showFatalAlert("无法创建 Metal 命令队列。")
            NSApp.terminate(nil)
            return
        }
        self.sharedCommandQueue = queue
        do {
            self.library = try MetalBootstrap.loadLibrary(device: dev)
            self.sharedResources = MetalSharedResources(device: dev, library: library)
        } catch {
            showFatalAlert("加载 Metal 着色器失败：\(error.localizedDescription)")
            NSApp.terminate(nil)
            return
        }

        loadPreferences()
        buildStatusMenu()

        occlusionMonitor.isPausedByUser = userPaused
        occlusionMonitor.autoPauseCovered = autoPauseCovered
        occlusionMonitor.pauseInLowPowerMode = pauseLowPower
        occlusionMonitor.onPauseReasonsChanged = { [weak self] reasons in
            DispatchQueue.main.async {
                self?.systemPauseReasons = reasons
                self?.syncPlaybackTimer()
                self?.updateMenuState()
            }
        }
        occlusionMonitor.onCoveredDisplaysChanged = { [weak self] covered in
            guard let self else { return }
            self.renderQueue.async {
                self.renderCoveredDisplayIDs = covered
            }
        }
        occlusionMonitor.onHiddenAreasChanged = { [weak self] areas in
            guard let self else { return }
            var regions: [CGDirectDisplayID: [MTLScissorRect]] = [:]
            for controller in self.windowControllers {
                let visible = VisibleArea.regions(
                    display: controller.window.frame, width: controller.physicalWidth,
                    height: controller.physicalHeight, hidden: areas
                )
                if !visible.isEmpty { regions[controller.screenID] = visible }
            }
            let snapshot = regions
            self.renderQueue.async { self.renderRegions = snapshot }
        }
        occlusionMonitor.start()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        rebuildDisplaysAndStart()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPacerAndDrain()
        cancelCurrentBake()
        occlusionMonitor.stop()
        NotificationCenter.default.removeObserver(self)
        for wc in windowControllers { wc.close() }
        windowControllers.removeAll()
        activeLoops.removeAll()
    }

    // MARK: - Preferences

    private func loadPreferences() {
        let ud = UserDefaults.standard
        if let savedStyle = ud.string(forKey: PrefKey.style), let s = GlyphStyle(rawValue: savedStyle) {
            self.style = s
        } else {
            self.style = .chars
        }
        if let savedEffect = ud.string(forKey: PrefKey.imageEffect), let fx = ImageEffect(rawValue: savedEffect) {
            self.imageEffect = fx
        } else {
            self.imageEffect = .grass
        }
        let savedScale = ud.integer(forKey: PrefKey.scale)
        self.scale = (1...4).contains(savedScale) ? savedScale : 2

        let savedFps = ud.integer(forKey: PrefKey.fps)
        self.fps = [24, 30, 60].contains(savedFps) ? savedFps : 60

        if ud.object(forKey: PrefKey.autoPauseCovered) != nil {
            self.autoPauseCovered = ud.bool(forKey: PrefKey.autoPauseCovered)
        } else {
            self.autoPauseCovered = true
        }
        if ud.object(forKey: PrefKey.pauseLowPower) != nil {
            self.pauseLowPower = ud.bool(forKey: PrefKey.pauseLowPower)
        } else {
            self.pauseLowPower = true
        }
        if ud.object(forKey: PrefKey.zeroDiskMode) != nil {
            self.zeroDiskMode = ud.bool(forKey: PrefKey.zeroDiskMode)
        } else {
            self.zeroDiskMode = true
        }
    }

    private func savePreferences() {
        let ud = UserDefaults.standard
        ud.set(style.rawValue, forKey: PrefKey.style)
        ud.set(imageEffect.rawValue, forKey: PrefKey.imageEffect)
        ud.set(scale, forKey: PrefKey.scale)
        ud.set(fps, forKey: PrefKey.fps)
        ud.set(autoPauseCovered, forKey: PrefKey.autoPauseCovered)
        ud.set(pauseLowPower, forKey: PrefKey.pauseLowPower)
        ud.set(zeroDiskMode, forKey: PrefKey.zeroDiskMode)
    }

    // MARK: - Status Bar Menu

    private func buildStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let sym = NSImage(systemSymbolName: "textformat.abc", accessibilityDescription: "动态 ASCII 壁纸") {
                sym.isTemplate = true
                button.image = sym
            } else {
                button.title = "ASCII"
            }
        }

        menu.delegate = self
        statusLineItem.isEnabled = false
        menu.addItem(statusLineItem)
        menu.addItem(.separator())

        // Style section
        let styleHeader = NSMenuItem(title: "字符风格", action: nil, keyEquivalent: "")
        styleHeader.isEnabled = false
        menu.addItem(styleHeader)
        for s in GlyphStyle.allCases {
            let item = NSMenuItem(title: s.menuTitle, action: #selector(selectStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = s.rawValue
            styleItems[s] = item
            menu.addItem(item)
        }
        menu.addItem(.separator())

        // Static image effect submenu
        let effectMenuItem = NSMenuItem(title: "静图特效", action: nil, keyEquivalent: "")
        let effectSubmenu = NSMenu(title: "静图特效")
        for fx in ImageEffect.allCases {
            let item = NSMenuItem(title: fx.displayName, action: #selector(selectEffect(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = fx.rawValue
            effectItems[fx] = item
            effectSubmenu.addItem(item)
        }
        effectMenuItem.submenu = effectSubmenu
        menu.addItem(effectMenuItem)
        menu.addItem(.separator())

        // Cell Scale section
        let scaleHeader = NSMenuItem(title: "字符大小", action: nil, keyEquivalent: "")
        scaleHeader.isEnabled = false
        menu.addItem(scaleHeader)
        let scaleLabels = [
            (1, "1×（5×7 细密）"),
            (2, "2×（10×14 推荐）"),
            (3, "3×（15×21 清晰）"),
            (4, "4×（20×28 粗大）"),
        ]
        for (sc, title) in scaleLabels {
            let item = NSMenuItem(title: title, action: #selector(selectScale(_:)), keyEquivalent: "")
            item.target = self
            item.tag = sc
            scaleItems[sc] = item
            menu.addItem(item)
        }
        menu.addItem(.separator())

        // FPS section
        let fpsHeader = NSMenuItem(title: "目标帧率", action: nil, keyEquivalent: "")
        fpsHeader.isEnabled = false
        menu.addItem(fpsHeader)
        let fpsLabels = [
            (24, "24 fps（超省电）"),
            (30, "30 fps（均衡）"),
            (60, "60 fps（极速丝滑）"),
        ]
        for (rate, title) in fpsLabels {
            let item = NSMenuItem(title: title, action: #selector(selectFps(_:)), keyEquivalent: "")
            item.target = self
            item.tag = rate
            fpsItems[rate] = item
            menu.addItem(item)
        }
        menu.addItem(.separator())

        wallpaperMenu.onChange = { [weak self] in self?.rebuildDisplaysAndStart() }
        wallpaperMenu.install(in: menu)
        menu.addItem(.separator())

        // Playback & power controls
        pauseResumeItem.target = self
        menu.addItem(pauseResumeItem)

        autoPauseItem.target = self
        menu.addItem(autoPauseItem)

        lowPowerItem.target = self
        menu.addItem(lowPowerItem)

        zeroDiskModeItem.target = self
        menu.addItem(zeroDiskModeItem)
        menu.addItem(.separator())

        clearDiskCacheItem.target = self
        menu.addItem(clearDiskCacheItem)

        let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateMenuState()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateMenuState()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem === clearDiskCacheItem {
            return CacheStore.diskCacheTotalBytes() > 0
        }
        return true
    }

    private func updateMenuState() {
        let memMB = Int(MemoryStats.current().physFootprintMB.rounded())
        var counted = Set<ObjectIdentifier>()
        let storedBytes = activeLoops.values.reduce(UInt64(0)) { total, loop in
            total + (counted.insert(ObjectIdentifier(loop)).inserted ? loop.bytes : 0)
        }
        let storedMB = storedBytes > 0 ? max(1, Int((Double(storedBytes) / (1024.0 * 1024.0)).rounded())) : 0
        let isMemLoop = activeLoops.values.first?.diskPath == nil
        let cacheBadge = isMemLoop ? "内存循环 \(storedMB)MB" : "磁盘缓存"

        switch engineState {
        case .idle:
            statusLineItem.title = "空闲 · \(memMB) MB"
            statusItem.button?.title = ""
        case .baking(let progress):
            let pct = Int((progress * 100.0).rounded())
            statusLineItem.title = "烘焙中（\(imageEffect.shortName)）\(pct)%…"
            statusItem.button?.title = " \(pct)%"
        case .failed(let msg):
            statusLineItem.title = "错误：\(msg)"
            statusItem.button?.title = ""
        case .playing(_, let cols, let rows, _, let activeFps):
            statusItem.button?.title = ""
            let reasons = activePauseReasons
            if reasons.isEmpty {
                let snap = displayPacer.telemetrySnapshot()
                if snap.sampleCount >= 5 {
                    statusLineItem.title = String(
                        format: "运行中 · %@ %d×%d · %.1f fps (1%%低 %.1f) · GPU %.1f ms · %@ · %d MB",
                        imageEffect.shortName,
                        cols,
                        rows,
                        snap.avgFps,
                        snap.onePercentLowFps,
                        snap.gpuMedianMs,
                        cacheBadge,
                        memMB
                    )
                } else {
                    statusLineItem.title = "运行中 · \(imageEffect.shortName) \(cols)×\(rows) · \(activeFps) fps · \(cacheBadge) · \(memMB) MB"
                }
            } else {
                let primary: PauseReason = reasons.contains(.userPaused) ? .userPaused
                    : reasons.contains(.screenLocked) ? .screenLocked
                    : reasons.contains(.displayAsleep) ? .displayAsleep
                    : reasons.contains(.lowPowerMode) ? .lowPowerMode
                    : .desktopOccluded
                statusLineItem.title = "已暂停（\(primary.displayLabel)）· \(cacheBadge) · \(memMB) MB"
            }
        }

        for (s, item) in styleItems {
            item.state = (s == style) ? .on : .off
        }
        for (fx, item) in effectItems {
            item.state = (fx == imageEffect) ? .on : .off
        }
        for (sc, item) in scaleItems {
            item.state = (sc == scale) ? .on : .off
        }
        for (rate, item) in fpsItems {
            item.state = (rate == fps) ? .on : .off
        }

        pauseResumeItem.title = userPaused ? "继续" : "暂停"
        autoPauseItem.state = autoPauseCovered ? .on : .off
        lowPowerItem.state = pauseLowPower ? .on : .off
        zeroDiskModeItem.state = zeroDiskMode ? .on : .off

        let diskCacheBytes = CacheStore.diskCacheTotalBytes()
        if diskCacheBytes == 0 {
            clearDiskCacheItem.title = "清理磁盘缓存（已清空）"
        } else if diskCacheBytes >= 1_073_741_824 {
            clearDiskCacheItem.title = String(format: "清理磁盘缓存（%.1f GB）", Double(diskCacheBytes) / 1_073_741_824.0)
        } else {
            let diskMB = max(1, Int((Double(diskCacheBytes) / (1024.0 * 1024.0)).rounded()))
            clearDiskCacheItem.title = "清理磁盘缓存（\(diskMB) MB）"
        }
    }

    // MARK: - Menu Actions

    @objc private func selectStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let next = GlyphStyle(rawValue: raw) else { return }
        guard next != style else { return }
        let changeSource = imageEffect == .breeze && (style == .chars || next == .chars)
        style = next
        savePreferences()
        if changeSource {
            rebuildDisplaysAndStart()
            return
        }
        if case .baking = engineState {
            updateMenuState()
            return
        }
        renderQueue.async { [weak self] in
            self?.renderStyle = next
        }
        updateMenuState()
        // Immediately reflect new style even when paused
        drawSingleFrameNow()
    }

    @objc private func selectEffect(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let next = ImageEffect(rawValue: raw) else { return }
        guard next != imageEffect else { return }
        imageEffect = next
        savePreferences()
        updateMenuState()
        rebuildDisplaysAndStart()
    }

    @objc private func selectScale(_ sender: NSMenuItem) {
        let next = sender.tag
        guard (1...4).contains(next), next != scale else { return }
        scale = next
        savePreferences()
        updateMenuState()
        rebuildDisplaysAndStart()
    }

    @objc private func selectFps(_ sender: NSMenuItem) {
        let next = sender.tag
        guard [24, 30, 60].contains(next), next != fps else { return }
        fps = next
        savePreferences()
        updateMenuState()
        rebuildDisplaysAndStart()
    }

    @objc private func toggleUserPause() {
        userPaused.toggle()
        occlusionMonitor.isPausedByUser = userPaused
        syncPlaybackTimer()
        updateMenuState()
    }

    @objc private func toggleAutoPauseCovered() {
        autoPauseCovered.toggle()
        occlusionMonitor.autoPauseCovered = autoPauseCovered
        savePreferences()
        updateMenuState()
    }

    @objc private func togglePauseLowPower() {
        pauseLowPower.toggle()
        occlusionMonitor.pauseInLowPowerMode = pauseLowPower
        savePreferences()
        updateMenuState()
    }

    @objc private func toggleZeroDiskMode() {
        zeroDiskMode.toggle()
        savePreferences()
        updateMenuState()
        rebuildDisplaysAndStart()
    }

    @objc private func clearDiskCache() {
        let activeDiskPaths = Set(activeLoops.values.compactMap(\.diskPath))
        _ = CacheStore.clearDiskCache(keeping: activeDiskPaths)
        updateMenuState()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    // MARK: - Display Management & Baking Pipeline

    @objc private func handleScreenParametersChanged() {
        displayPacer.updateDisplay(CGMainDisplayID())
        rebuildDisplaysAndStart(onlyIfChanged: true)
    }

    private func cancelCurrentBake() {
        cancelLock.lock()
        bakeGeneration &+= 1
        cancelLock.unlock()
    }

    private func currentBakeGeneration() -> UInt64 {
        cancelLock.lock()
        defer { cancelLock.unlock() }
        return bakeGeneration
    }

    private func rebuildDisplaysAndStart(onlyIfChanged: Bool = false) {
        let screens = NSScreen.screens
        let selection = wallpaperMenu.selection
        let existing = Dictionary(uniqueKeysWithValues: windowControllers.map { ($0.screenID, $0) })
        let configs = screens.map { screen in
            let base = RenderConfig(
                imagePath: selection.imagePath(for: DisplayWallpapers.key(for: screen)),
                gridWidth: 1920, gridHeight: 1080, scale: scale, fps: fps, loopSeconds: 12, effect: imageEffect
            )
            return WallpaperWindowController.makeScreenConfig(screen: screen, base: base)
        }
        let sameGeometry = screens.count == existing.count && zip(screens, configs).allSatisfy { screen, config in
            guard let controller = existing[WallpaperWindowController.displayID(for: screen)] else { return false }
            return controller.window.frame == screen.frame
                && controller.metalView.metalLayer.contentsScale == screen.backingScaleFactor
                && controller.physicalWidth == config.gridWidth && controller.physicalHeight == config.gridHeight
        }
        if onlyIfChanged && sameGeometry && zip(screens, configs).allSatisfy({ screen, config in
            existing[WallpaperWindowController.displayID(for: screen)]?.config == config
        }) { return }

        cancelCurrentBake()
        let generation = currentBakeGeneration()
        if !sameGeometry { stopPacerAndDrain() }
        var remaining = existing
        windowControllers = zip(screens, configs).map { screen, config in
            let display = WallpaperWindowController.displayID(for: screen)
            guard let controller = remaining.removeValue(forKey: display) else {
                return WallpaperWindowController(screen: screen, device: device, baseConfig: config,
                                                 maximumDrawableCount: drawableCount)
            }
            if sameGeometry {
                controller.config = config
            } else {
                controller.updateScreen(screen, baseConfig: config)
            }
            return controller
        }
        for controller in remaining.values { controller.close() }
        if !sameGeometry {
            let windows = Dictionary(uniqueKeysWithValues: windowControllers.map { ($0.screenID, $0.window) })
            occlusionMonitor.trackWindows(windows)
        }
        guard !screens.isEmpty else {
            activeLoops.removeAll()
            engineState = .idle
            updateMenuState()
            return
        }

        let previous = Array(activeLoops.values)
        let fallbackPaths = [selection.defaultPath, MetalBootstrap.bundledGrassPath() ?? ""]
        let requestedStyle = style
        let memoryOnly = zeroDiskMode
        let device = self.device!
        let library = self.library!
        engineState = .baking(progress: 0)
        lastReportedBakePct = 0
        updateMenuState()

        bakeQueue.async { [weak self] in
            guard let self, self.currentBakeGeneration() == generation else { return }
            do {
                let loops = try WallpaperLoop.prepare(
                    configs: configs, fallbackPaths: fallbackPaths, style: requestedStyle, zeroDiskMode: memoryOnly,
                    reusing: previous, device: device, library: library,
                    commandQueue: self.sharedCommandQueue, sharedResources: self.sharedResources,
                    progress: { fraction in
                        let pct = Int((fraction * 100).rounded())
                        DispatchQueue.main.async {
                            guard self.currentBakeGeneration() == generation,
                                  pct - self.lastReportedBakePct >= 2 else { return }
                            self.lastReportedBakePct = pct
                            self.engineState = .baking(progress: fraction)
                            self.updateMenuState()
                        }
                    },
                    shouldCancel: { self.currentBakeGeneration() != generation }
                )
                DispatchQueue.main.async {
                    guard self.currentBakeGeneration() == generation else { return }
                    self.attachPlayersAndStart(loops)
                }
            } catch BakerError.cancelled {
                return
            } catch {
                DispatchQueue.main.async {
                    guard self.currentBakeGeneration() == generation else { return }
                    self.engineState = .failed(error.localizedDescription)
                    self.updateMenuState()
                }
            }
        }
    }

    private func attachPlayersAndStart(_ loops: [RenderConfig: WallpaperLoop]) {
        do {
            guard let first = windowControllers.first?.config else { return }
            var next: [CGDirectDisplayID: WallpaperLoop] = [:]
            var replacements: [(WallpaperWindowController, MetalPlayer)] = []
            for controller in windowControllers {
                let config = controller.config
                guard let loop = loops[config] else { throw PlayerError.textureFailed("Missing display source") }
                next[controller.screenID] = loop
                if activeLoops[controller.screenID] === loop, controller.player != nil { continue }
                let player = try MetalPlayer(
                    device: device, library: library, frameSource: loop.frameSource, breeze: loop.breeze,
                    gridWidth: config.gridWidth, gridHeight: config.gridHeight, scale: config.scale,
                    physicalOutputWidth: controller.physicalWidth, physicalOutputHeight: controller.physicalHeight,
                    commandQueue: sharedCommandQueue, sharedResources: sharedResources
                )
                replacements.append((controller, player))
            }

            let controllers = windowControllers
            let activeStyle = style
            let coveredDisplays = occlusionMonitor.coveredDisplayIDs
            let resetClock = activeLoops.values.first?.config.frameCount != first.frameCount
            if resetClock {
                stopPacerAndDrain()
                displayPacer.updateMaxInFlight(drawableCount)
                for controller in controllers { controller.updateMaximumDrawableCount(drawableCount) }
            }
            // A player switch must be atomic with respect to the shared render queue.
            renderQueue.sync {
                for (controller, player) in replacements { controller.player = player }
                self.renderControllers = controllers
                self.renderStyle = activeStyle
                self.renderFrameCount = first.frameCount
                if resetClock { self.renderCurrentFrame = 0 }
                self.renderCoveredDisplayIDs = coveredDisplays
            }
            activeLoops = next
            wallpaperMenu.displayedPaths = next.mapValues { $0.config.imagePath }
            if resetClock {
                displayPacer.resetTelemetry()
                displayPacer.configure(
                    loopSeconds: Double(first.frameCount) / Double(first.fps),
                    frameCount: first.frameCount, displayID: CGMainDisplayID()
                ) { [weak self] frameIndex, onPresented, onComplete in
                    guard let self else { return false }
                    return self.encodeVisibleDisplaysOnRenderQueue(
                        frameIndex: frameIndex, onPresented: onPresented, onComplete: onComplete
                    )
                }
            }
            engineState = .playing(
                cachePath: loops[first]?.diskPath ?? "", cols: first.cols,
                rows: first.rows, frameCount: first.frameCount, fps: first.fps
            )
            if resetClock && !isPaused { drawSingleFrameNow() }
            syncPlaybackTimer()
            updateMenuState()
        } catch {
            engineState = .failed(error.localizedDescription)
            updateMenuState()
        }
    }

    // MARK: - VSync Playback Pacer (0 wakeups / 0 Metal calls when paused)

    private func syncPlaybackTimer() {
        guard !windowControllers.isEmpty, windowControllers.allSatisfy({ $0.player != nil }) else {
            stopPacerAndDrain()
            return
        }
        if isPaused {
            stopPacerAndDrain()
            // A paused wallpaper may be uncovered long after its last partial update.
            if (userPaused || systemPauseReasons.contains(.lowPowerMode))
                && systemPauseReasons.isDisjoint(with: [.displayAsleep, .screenLocked, .desktopOccluded]) {
                drawSingleFrameNow()
            }
        } else {
            let controllersSnapshot = windowControllers
            renderQueue.async { [weak self] in self?.renderControllers = controllersSnapshot }
            displayPacer.start()
        }
    }

    private func stopPacerAndDrain() {
        displayPacer.stopAndDrain()
        renderQueue.sync {
            self.renderControllers = []
        }
    }

    private func encodeVisibleDisplaysOnRenderQueue(
        frameIndex: Int,
        onPresented: ((Double) -> Void)?,
        onComplete: @escaping (_ gpuMs: Double, _ cpuEncodeMs: Double, _ completedTime: Double) -> Void
    ) -> Bool {
        renderCurrentFrame = frameIndex
        let activeStyle = renderStyle
        let controllers = renderControllers
        guard controllers.contains(where: { !renderCoveredDisplayIDs.contains($0.screenID) }),
              let cmd = sharedCommandQueue.makeCommandBufferWithUnretainedReferences()
                  ?? sharedCommandQueue.makeCommandBuffer() else { return false }
        var encodedAny = false
        var retainedResources: [(MetalPlayer, CAMetalDrawable)] = []
        retainedResources.reserveCapacity(controllers.count)
        var updates: [MetalPlayer.SurfaceUpdate] = []
        var totalCpuEncodeMs: Double = 0

        // Draw through a drag before AppKit reports the newly exposed windows.
        let dragging = !renderRegions.isEmpty && CGEventSource.buttonState(.combinedSessionState, button: .left)
        for wc in controllers where !renderCoveredDisplayIDs.contains(wc.screenID) {
            let regions = dragging ? [] : renderRegions[wc.screenID] ?? []
            if wc.encodeDraw(frameIndex: frameIndex, style: activeStyle, on: cmd,
                             regions: regions, registerCompletion: { updates.append($0) },
                             retainResources: { retainedResources.append(($0, $1)) },
                             onPresented: encodedAny ? nil : onPresented) {
                encodedAny = true
                totalCpuEncodeMs += wc.player?.lastCpuEncodeTimeMs ?? 0
            }
        }

        guard encodedAny else { return false }
        let cpuEncodeMs = totalCpuEncodeMs
        cmd.addCompletedHandler { [updates, retainedResources] cb in
            defer { withExtendedLifetime(retainedResources) {} }
            if cb.status == .completed { for update in updates { update.complete() } }
            let gpuMs = (cb.gpuEndTime > cb.gpuStartTime) ? (cb.gpuEndTime - cb.gpuStartTime) * 1000.0 : 0.0
            onComplete(gpuMs, cpuEncodeMs, cb.gpuEndTime)
        }
        cmd.commit()
        return true
    }

    private func drawSingleFrameNow() {
        let controllersSnapshot = windowControllers
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.renderControllers = controllersSnapshot
            let styleSnapshot = self.renderStyle
            let frame = self.renderCurrentFrame % max(1, self.renderFrameCount)
            guard let cmd = self.sharedCommandQueue.makeCommandBuffer() else { return }
            var encodedAny = false
            for wc in controllersSnapshot {
                if wc.encodeDraw(frameIndex: frame, style: styleSnapshot, on: cmd) {
                    encodedAny = true
                }
            }
            if encodedAny {
                cmd.commit()
            }
        }
    }

    private func showFatalAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "动态 ASCII 壁纸"
        alert.informativeText = message
        alert.alertStyle = .critical
        alert.runModal()
    }
}
