import AppKit
import Metal

enum VisibleArea {
    // Inputs use AppKit screen coordinates. Metal's scissor origin is top left.
    static func regions(display: CGRect, width: Int, height: Int, hidden: [CGRect]) -> [MTLScissorRect] {
        guard !hidden.isEmpty, display.width > 0, display.height > 0, width > 0, height > 0 else { return [] }
        let horizontal = CGFloat(width) / display.width
        let vertical = CGFloat(height) / display.height
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        var visible = [bounds]
        for area in hidden {
            // Round inward and keep a filter footprint around every exposed edge.
            let clipped = display.intersection(area)
            guard !clipped.isEmpty else { continue }
            let left = ceil((clipped.minX - display.minX) * horizontal) + 2
            let right = floor((clipped.maxX - display.minX) * horizontal) - 2
            let top = ceil((display.maxY - clipped.maxY) * vertical) + 2
            let bottom = floor((display.maxY - clipped.minY) * vertical) - 2
            guard left < right, top < bottom else { continue }
            let cut = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            visible = visible.flatMap { rect -> [CGRect] in
                let overlap = rect.intersection(cut)
                guard !overlap.isEmpty else { return [rect] }
                return [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: overlap.minY - rect.minY),
                    CGRect(x: rect.minX, y: overlap.maxY, width: rect.width, height: rect.maxY - overlap.maxY),
                    CGRect(x: rect.minX, y: overlap.minY, width: overlap.minX - rect.minX, height: overlap.height),
                    CGRect(x: overlap.maxX, y: overlap.minY, width: rect.maxX - overlap.maxX, height: overlap.height)
                ].filter { !$0.isEmpty }
            }
        }
        guard visible != [bounds] else { return [] }
        return visible.map {
            MTLScissorRect(x: Int($0.minX), y: Int($0.minY), width: Int($0.width), height: Int($0.height))
        }
    }
}

// A window's global alpha cannot identify vibrancy or transparent content.
// Ask AppKit whether a mouse-transparent window inside the proposed cutout is visible.
final class OcclusionProbe {
    let window: NSWindow
    private let frame: CGRect
    private(set) var settled = false

    init(frame: CGRect, onReady: @escaping () -> Void) {
        self.frame = frame
        window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(Int(CGWindowLevelForKey(.desktopWindow)) + 2)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        window.setFrame(frame, display: false)
        window.orderFrontRegardless()
        // A newly ordered window may report an empty occlusion state until the first commit.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self else { return }
            self.settled = true
            onReady()
        }
    }

    var hidden: Bool {
        settled && window.isVisible && window.isOnActiveSpace && window.frame == frame
            && !window.occlusionState.contains(.visible)
    }

    deinit { window.close() }
}
