import AppKit
import UniformTypeIdentifiers

struct DisplayWallpapers {
    private(set) var defaultPath: String
    private(set) var imagePaths: [String: String]

    init(defaults: UserDefaults, bundledPath: String) {
        defaultPath = defaults.string(forKey: PrefKey.imagePath) ?? bundledPath
        imagePaths = defaults.dictionary(forKey: PrefKey.displayImages) as? [String: String] ?? [:]
    }

    func imagePath(for key: String) -> String {
        imagePaths[key] ?? defaultPath
    }

    mutating func select(_ path: String?, for key: String) {
        imagePaths[key] = path
    }

    mutating func applyToConnected(_ path: String, keys: [String]) {
        defaultPath = path
        for key in keys { imagePaths.removeValue(forKey: key) }
    }

    func save(to defaults: UserDefaults) {
        defaults.set(defaultPath, forKey: PrefKey.imagePath)
        let persistent = imagePaths.filter { !$0.key.hasPrefix("session-") }
        if persistent.isEmpty {
            defaults.removeObject(forKey: PrefKey.displayImages)
        } else {
            defaults.set(persistent, forKey: PrefKey.displayImages)
        }
    }

    static func key(for screen: NSScreen) -> String {
        let display = WallpaperWindowController.displayID(for: screen)
        // A transient display number may identify a different monitor after reconnecting.
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else {
            return "session-\(display)"
        }
        return CFUUIDCreateString(nil, uuid) as String
    }
}

final class WallpaperMenu: NSObject, NSMenuDelegate {
    private let defaults: UserDefaults
    private let bundledPath: String
    private(set) var selection: DisplayWallpapers
    var onChange: (() -> Void)?
    var displayedPaths: [CGDirectDisplayID: String] = [:]

    init(defaults: UserDefaults, bundledPath: String) {
        self.defaults = defaults
        self.bundledPath = bundledPath
        self.selection = DisplayWallpapers(defaults: defaults, bundledPath: bundledPath)
    }

    func install(in parent: NSMenu) {
        let screens = parent.addItem(withTitle: "分屏壁纸", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: screens.title)
        submenu.delegate = self
        menuNeedsUpdate(submenu)
        screens.submenu = submenu
        parent.addItem(withTitle: "为所有已连接屏幕选择图片…", action: #selector(choose(_:)), keyEquivalent: "").target = self
        parent.addItem(withTitle: "所有已连接屏幕恢复默认草地", action: #selector(reset), keyEquivalent: "").target = self
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func filename(_ path: String) -> String {
            let name = URL(fileURLWithPath: path).lastPathComponent
            return name.count <= 36 ? name : "\(name.prefix(22))…\(name.suffix(12))"
        }
        let commonName = filename(selection.defaultPath)
        for (index, screen) in NSScreen.screens.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            let key = DisplayWallpapers.key(for: screen)
            let display = WallpaperWindowController.displayID(for: screen)
            let number = display == CGMainDisplayID() ? "主屏" : "屏幕 \(index + 1)"
            let orientation = screen.frame.width >= screen.frame.height ? "横屏" : "竖屏"
            let title = "\(number) · \(screen.localizedName) · \(orientation)"
            let header = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            header.isEnabled = false
            let requested = selection.imagePath(for: key)
            let path = displayedPaths[display] ?? requested
            let name = filename(path)
            let current = path == requested ? "当前图片 · \(name)" : "临时使用 · \(name)"
            let file = menu.addItem(withTitle: current, action: nil, keyEquivalent: "")
            file.toolTip = path
            file.isEnabled = false
            let choose = menu.addItem(withTitle: "选择图片…", action: #selector(choose(_:)), keyEquivalent: "")
            choose.representedObject = key
            choose.target = self
            let follow = menu.addItem(withTitle: "跟随默认图片（\(commonName)）", action: #selector(followDefault(_:)), keyEquivalent: "")
            follow.toolTip = selection.defaultPath
            follow.representedObject = key
            follow.target = self
            follow.state = selection.imagePaths[key] == nil ? .on : .off
        }
    }

    @objc private func choose(_ sender: NSMenuItem) {
        let key = sender.representedObject as? String
        let panel = NSOpenPanel()
        if let key {
            guard let screen = NSScreen.screens.first(where: { DisplayWallpapers.key(for: $0) == key }) else { return }
            panel.title = "选择壁纸 · \(screen.localizedName)"
        } else {
            panel.title = "为所有已连接屏幕选择壁纸"
        }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard MetalBaker.loadCGImage(at: url.path) != nil else {
            let alert = NSAlert()
            alert.messageText = "无法读取这张图片"
            alert.informativeText = url.lastPathComponent
            alert.runModal()
            return
        }
        if let key {
            selection.select(url.path, for: key)
        } else {
            selection.applyToConnected(url.path, keys: NSScreen.screens.map(DisplayWallpapers.key))
        }
        apply()
    }

    @objc private func followDefault(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, selection.imagePaths[key] != nil else { return }
        selection.select(nil, for: key)
        apply()
    }

    @objc private func reset() {
        guard !bundledPath.isEmpty else { return }
        selection.applyToConnected(bundledPath, keys: NSScreen.screens.map(DisplayWallpapers.key))
        apply()
    }

    private func apply() {
        selection.save(to: defaults)
        onChange?()
    }
}
