import AppKit
import CoreGraphics
import Foundation

final class OcclusionMonitor {
    var isPausedByUser = false {
        didSet { if oldValue != isPausedByUser { refreshVisibility() } }
    }
    var autoPauseCovered = true {
        didSet { if oldValue != autoPauseCovered { refreshVisibility() } }
    }
    var pauseInLowPowerMode = true {
        didSet { if oldValue != pauseInLowPowerMode { refreshPowerState() } }
    }

    var onPauseReasonsChanged: ((Set<PauseReason>) -> Void)?
    var onCoveredDisplaysChanged: ((Set<CGDirectDisplayID>) -> Void)?
    var onHiddenAreasChanged: (([CGRect]) -> Void)?

    private(set) var reasons: Set<PauseReason> = []
    private(set) var coveredDisplayIDs: Set<CGDirectDisplayID> = []
    private var wallpaperWindows: [CGDirectDisplayID: NSWindow] = [:]
    private var probes: [OcclusionProbe] = []
    private var hiddenAreas: [CGRect] = []
    private let occlusionQueue = DispatchQueue(label: "com.livingascii.occlusion", qos: .utility)
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var timer: DispatchSourceTimer?
    private var generation = 0
    private static let anyInput = CGEventType(rawValue: UInt32.max)! // kCGAnyInputEventType is a C macro.
    private let pollIntervals: [(seconds: Double, leeway: Int)] = [(2, 500), (6, 1500), (15, 3000)]
    private var pollIndex = 0

    func start() {
        guard timer == nil else { return }
        let source = DispatchSource.makeTimerSource(queue: .main)
        source.setEventHandler { [weak self] in self?.scanWindows() }
        timer = source
        source.resume()

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification) { $0.setPaused(.displayAsleep, true) }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { $0.setPaused(.displayAsleep, false) }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            observe(workspace, name) { $0.refreshVisibility() }
        }
        observe(workspace, NSWorkspace.activeSpaceDidChangeNotification) { $0.resetAreas() }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { $0.setPaused(.screenLocked, true) }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { $0.setPaused(.screenLocked, false) }
        observe(.default, .NSProcessInfoPowerStateDidChange) { $0.refreshPowerState() }
        observe(.default, NSApplication.didChangeScreenParametersNotification) { $0.resetAreas() }

        let center = NotificationCenter.default
        let observer = center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification,
                                          object: nil, queue: .main) { [weak self] event in
            guard let self, let window = event.object as? NSWindow else { return }
            if self.wallpaperWindows.values.contains(where: { $0 === window }) {
                self.refreshVisibility()
            } else if self.probes.contains(where: { $0.window === window }) {
                self.publishAreas()
                self.schedulePoll(0)
            }
        }
        observers.append((center, observer))
        refreshPowerState()
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping (OcclusionMonitor) -> Void) {
        let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            if let self { action(self) }
        }
        observers.append((center, observer))
    }

    func stop() {
        timer?.cancel()
        timer = nil
        generation += 1
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        wallpaperWindows.removeAll()
        probes.removeAll()
    }

    deinit { stop() }

    func trackWindows(_ windows: [CGDirectDisplayID: NSWindow]) {
        wallpaperWindows = windows
        resetAreas()
    }

    private func resetAreas() {
        replaceProbes([])
        refreshVisibility()
    }

    private func refreshPowerState() {
        setPaused(.lowPowerMode, pauseInLowPowerMode && ProcessInfo.processInfo.isLowPowerModeEnabled)
    }

    private func setPaused(_ reason: PauseReason, _ active: Bool) {
        let previous = reasons
        if active { reasons.insert(reason) } else { reasons.remove(reason) }
        if previous != reasons { onPauseReasonsChanged?(reasons) }
        if reason != .desktopOccluded { refreshVisibility() }
    }

    private func refreshVisibility() {
        guard let timer else { return }
        generation += 1
        let covered = Set(wallpaperWindows.compactMap { id, window in
            autoPauseCovered && window.isVisible && !window.occlusionState.contains(.visible) ? id : nil
        })
        if covered != coveredDisplayIDs {
            coveredDisplayIDs = covered
            onCoveredDisplaysChanged?(covered)
        }
        setPaused(.desktopOccluded, !wallpaperWindows.isEmpty && covered.count == wallpaperWindows.count)
        guard !isPausedByUser, autoPauseCovered, reasons.isEmpty, !wallpaperWindows.isEmpty else {
            timer.schedule(deadline: .distantFuture)
            replaceProbes([])
            return
        }
        schedulePoll(0)
        scanWindows(allowBackoff: false)
    }

    private func schedulePoll(_ index: Int) {
        pollIndex = index
        let interval = pollIntervals[index]
        timer?.schedule(deadline: .now() + interval.seconds, repeating: interval.seconds,
                        leeway: .milliseconds(interval.leeway))
    }

    private func scanWindows(allowBackoff: Bool = true) {
        guard !isPausedByUser, autoPauseCovered, reasons.isEmpty, !wallpaperWindows.isEmpty,
              let primary = NSScreen.screens.first else { return }
        let primaryHeight = primary.frame.height
        let displays = wallpaperWindows.filter { !coveredDisplayIDs.contains($0.key) }.values.map(\.frame)
        let requested = generation
        occlusionQueue.async { [weak self] in
            let frames = Self.candidates(displays: displays, primaryHeight: primaryHeight)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == requested else { return }
                let changed = self.replaceProbes(frames)
                let idle = allowBackoff && !changed && CGEventSource.secondsSinceLastEventType(
                    .combinedSessionState, eventType: Self.anyInput) >= 4
                let index = idle ? min(self.pollIndex + 1, self.pollIntervals.count - 1) : 0
                if index != self.pollIndex { self.schedulePoll(index) }
            }
        }
    }

    private static func candidates(displays: [CGRect], primaryHeight: CGFloat) -> [CGRect] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let frames = windows.compactMap { info -> CGRect? in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  info[kCGWindowAlpha as String] as? Double == 1,
                  info[kCGWindowOwnerPID as String] as? Int32 != ownPID,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return CGRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
        }
        return displays.flatMap { screen -> [CGRect] in
            var selected: [CGRect] = []
            // Leave rounded corners outside the probe. Bound window and draw-call overhead.
            let intersections: [CGRect] = frames.map { screen.intersection($0) }
            var candidates = intersections.filter { $0.width > 96 && $0.height > 96 }
            candidates.sort { lhs, rhs in
                let leftArea = lhs.width * lhs.height
                return leftArea > rhs.width * rhs.height
            }
            for candidate in candidates {
                let interior = candidate.insetBy(dx: 32, dy: 32).integral
                if selected.contains(where: { $0.contains(interior) }) { continue }
                selected.append(interior)
                if selected.count == 4 { break }
            }
            return selected
        }
    }

    @discardableResult
    private func replaceProbes(_ frames: [CGRect]) -> Bool {
        if frames.elementsEqual(probes, by: { $0 == $1.window.frame }) { return false }
        let previous = probes
        probes = frames.map { frame in
            previous.first(where: { $0.window.frame == frame }) ??
                OcclusionProbe(frame: frame) { [weak self] in self?.publishAreas() }
        }
        publishAreas()
        return true
    }

    private func publishAreas() {
        let areas = probes.filter(\.hidden).map { $0.window.frame.insetBy(dx: 8, dy: 8) }
        guard areas != hiddenAreas else { return }
        hiddenAreas = areas
        onHiddenAreasChanged?(areas)
    }
}
