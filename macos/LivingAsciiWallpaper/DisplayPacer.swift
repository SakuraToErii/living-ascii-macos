import Foundation
import CoreVideo
import CoreGraphics

struct TelemetrySnapshot {
    let sampleCount: Int
    let avgFps: Double
    let onePercentLowFps: Double
    let p50FrameMs: Double
    let p99FrameMs: Double
    let maxFrameMs: Double
    let gpuMedianMs: Double
    let gpuP99Ms: Double
    let cpuEncodeMedianMs: Double
}

final class DisplayPacer {
    typealias RenderHandler = (
        _ frameIndex: Int,
        _ onPresented: @escaping (Double) -> Void,
        _ onComplete: @escaping (_ gpuMs: Double, _ cpuEncodeMs: Double) -> Void
    ) -> Bool

    let renderQueue: DispatchQueue
    private let maxInFlight: Int
    private let inFlightSemaphore: DispatchSemaphore

    private var displayLink: CVDisplayLink?
    private var isRunning: Bool = false

    private let stateLock = NSLock()
    private var loopSeconds: Double = 12.0
    private var frameCount: Int = 720
    private var anchorSec: Double = 0
    private var lastSubmittedFrame: Int = -1
    private var isEncoding: Bool = false
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var renderHandler: RenderHandler?

    private let telemetryLock = NSLock()
    private static let windowCapacity = 120
    private var frameIntervalsMs = [Double](repeating: 0, count: windowCapacity)
    private var frameIntervalWriteIdx = 0
    private var frameIntervalCount = 0
    private var gpuTimesMs = [Double](repeating: 0, count: windowCapacity)
    private var gpuWriteIdx = 0
    private var gpuCount = 0
    private var cpuEncodeTimesMs = [Double](repeating: 0, count: windowCapacity)
    private var cpuWriteIdx = 0
    private var cpuCount = 0
    private var lastPresentedTime: Double = 0

    // Optional raw collectors for CLI benchmarking (nil during normal app operation)
    var onPresentedSample: ((Double) -> Void)?
    var onCompletedSample: ((_ gpuMs: Double, _ cpuEncodeMs: Double) -> Void)?

    init(renderQueue: DispatchQueue, maxInFlight: Int = 3) {
        self.renderQueue = renderQueue
        self.maxInFlight = max(1, maxInFlight)
        self.inFlightSemaphore = DispatchSemaphore(value: self.maxInFlight)
    }

    deinit {
        if let link = displayLink {
            if isRunning {
                CVDisplayLinkStop(link)
                isRunning = false
            }
            displayLink = nil
        }
    }

    func configure(
        loopSeconds: Double,
        frameCount: Int,
        displayID: CGDirectDisplayID = CGMainDisplayID(),
        handler: @escaping RenderHandler
    ) {
        stateLock.lock()
        self.loopSeconds = max(0.1, loopSeconds)
        self.frameCount = max(1, frameCount)
        self.currentDisplayID = displayID
        self.renderHandler = handler
        self.anchorSec = 0
        self.lastSubmittedFrame = -1
        stateLock.unlock()

        if let link = displayLink {
            CVDisplayLinkSetCurrentCGDisplay(link, displayID)
        }
    }

    func updateDisplay(_ displayID: CGDirectDisplayID) {
        stateLock.lock()
        self.currentDisplayID = displayID
        stateLock.unlock()
        if let link = displayLink {
            CVDisplayLinkSetCurrentCGDisplay(link, displayID)
        }
    }

    func start() {
        if isRunning { return }

        if displayLink == nil {
            var linkRef: CVDisplayLink?
            let status = CVDisplayLinkCreateWithActiveCGDisplays(&linkRef)
            guard status == kCVReturnSuccess, let link = linkRef else { return }

            stateLock.lock()
            let dispID = currentDisplayID
            stateLock.unlock()
            CVDisplayLinkSetCurrentCGDisplay(link, dispID)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            CVDisplayLinkSetOutputCallback(link, { _, _, inOutputTime, _, _, userInfo -> CVReturn in
                guard let userInfo else { return kCVReturnSuccess }
                let pacer = Unmanaged<DisplayPacer>.fromOpaque(userInfo).takeUnretainedValue()
                pacer.handleDisplayLinkTick(outputTime: inOutputTime.pointee)
                return kCVReturnSuccess
            }, userInfo)
            self.displayLink = link
        }

        stateLock.lock()
        anchorSec = 0
        lastSubmittedFrame = -1
        stateLock.unlock()

        telemetryLock.lock()
        lastPresentedTime = 0
        telemetryLock.unlock()

        if let link = displayLink {
            let startStatus = CVDisplayLinkStart(link)
            isRunning = (startStatus == kCVReturnSuccess)
        }
    }

    // Stops CVDisplayLink (0 wakeups/sec), waits for queued render encodes, and drains all in-flight GPU buffers.
    func stopAndDrain() {
        if let link = displayLink, isRunning {
            CVDisplayLinkStop(link)
            isRunning = false
        }

        // Wait for any renderQueue block dispatched before CVDisplayLinkStop completed
        renderQueue.sync {}

        // Acquire and release all permits so every in-flight MTLCommandBuffer has completed
        for _ in 0..<maxInFlight {
            inFlightSemaphore.wait()
        }
        for _ in 0..<maxInFlight {
            inFlightSemaphore.signal()
        }

        telemetryLock.lock()
        lastPresentedTime = 0
        telemetryLock.unlock()
    }

    func resetTelemetry() {
        telemetryLock.lock()
        frameIntervalWriteIdx = 0
        frameIntervalCount = 0
        gpuWriteIdx = 0
        gpuCount = 0
        cpuWriteIdx = 0
        cpuCount = 0
        lastPresentedTime = 0
        telemetryLock.unlock()
    }

    func telemetrySnapshot() -> TelemetrySnapshot {
        telemetryLock.lock()
        let intervals = Array(frameIntervalsMs[0..<frameIntervalCount])
        let gpus = Array(gpuTimesMs[0..<gpuCount])
        let cpus = Array(cpuEncodeTimesMs[0..<cpuCount])
        telemetryLock.unlock()

        guard !intervals.isEmpty else {
            return TelemetrySnapshot(
                sampleCount: 0,
                avgFps: 0,
                onePercentLowFps: 0,
                p50FrameMs: 0,
                p99FrameMs: 0,
                maxFrameMs: 0,
                gpuMedianMs: Self.percentile(gpus, 0.50),
                gpuP99Ms: Self.percentile(gpus, 0.99),
                cpuEncodeMedianMs: Self.percentile(cpus, 0.50)
            )
        }

        let avgMs = intervals.reduce(0, +) / Double(intervals.count)
        let p50 = Self.percentile(intervals, 0.50)
        let p99 = Self.percentile(intervals, 0.99)
        let maxMs = intervals.max() ?? 0
        let avgFps = avgMs > 0 ? 1000.0 / avgMs : 0
        let low1Fps = p99 > 0 ? 1000.0 / p99 : 0

        return TelemetrySnapshot(
            sampleCount: intervals.count,
            avgFps: avgFps,
            onePercentLowFps: low1Fps,
            p50FrameMs: p50,
            p99FrameMs: p99,
            maxFrameMs: maxMs,
            gpuMedianMs: Self.percentile(gpus, 0.50),
            gpuP99Ms: Self.percentile(gpus, 0.99),
            cpuEncodeMedianMs: Self.percentile(cpus, 0.50)
        )
    }

    private func handleDisplayLinkTick(outputTime: CVTimeStamp) {
        let freq = CVGetHostClockFrequency()
        let hostTime = outputTime.hostTime != 0 ? outputTime.hostTime : CVGetCurrentHostTime()
        let outputSec = Double(hostTime) / (freq > 0 ? freq : 1_000_000_000.0)

        stateLock.lock()
        if anchorSec == 0 {
            anchorSec = outputSec
        }
        let elapsed = max(0.0, outputSec - anchorSec)
        let loopSec = loopSeconds
        let count = frameCount
        let targetFps = Double(count) / loopSec
        let displayHz: Double
        if outputTime.videoRefreshPeriod > 0 && outputTime.videoTimeScale > 0 {
            displayHz = Double(outputTime.videoTimeScale) / Double(outputTime.videoRefreshPeriod)
        } else {
            displayHz = 60.0
        }
        let targetFrame: Int
        if abs(targetFps - displayHz) < 1.5 {
            // Lock 1:1 to hardware VSync crystal to prevent sub-Hz beat frame skips.
            targetFrame = lastSubmittedFrame < 0 ? 0 : ((lastSubmittedFrame + 1) % count)
        } else {
            // Sub-rate pacing (e.g. 24/30 fps on 60Hz, or 60 fps on 120Hz ProMotion).
            let totalSteps = Int(floor((elapsed / loopSec) * Double(count) + 0.125))
            targetFrame = ((totalSteps % count) + count) % count
        }
        if targetFrame == lastSubmittedFrame || isEncoding {
            stateLock.unlock()
            return
        }
        let handler = renderHandler
        stateLock.unlock()

        guard let handler else { return }

        // Non-blocking back-pressure check: skip cleanly if GPU is saturated by foreground app
        guard inFlightSemaphore.wait(timeout: .now()) == .success else {
            return
        }

        stateLock.lock()
        if isEncoding {
            stateLock.unlock()
            inFlightSemaphore.signal()
            return
        }
        isEncoding = true
        lastSubmittedFrame = targetFrame
        stateLock.unlock()

        renderQueue.async { [weak self] in
            guard let self else { return }
            var submitted = false
            defer {
                self.stateLock.lock()
                self.isEncoding = false
                self.stateLock.unlock()
                if !submitted {
                    self.inFlightSemaphore.signal()
                }
            }
            submitted = handler(
                targetFrame,
                { [weak self] presentedTime in
                    self?.recordPresentedTime(presentedTime)
                },
                { [weak self] gpuMs, cpuEncodeMs in
                    guard let self else { return }
                    self.recordCompletedMetrics(gpuMs: gpuMs, cpuEncodeMs: cpuEncodeMs)
                    self.inFlightSemaphore.signal()
                }
            )
        }
    }

    private func recordPresentedTime(_ presentedTime: Double) {
        onPresentedSample?(presentedTime)

        telemetryLock.lock()
        if lastPresentedTime > 0 && presentedTime > lastPresentedTime {
            let dtMs = (presentedTime - lastPresentedTime) * 1000.0
            if dtMs > 0.5 && dtMs < 500.0 {
                frameIntervalsMs[frameIntervalWriteIdx] = dtMs
                frameIntervalWriteIdx = (frameIntervalWriteIdx + 1) % Self.windowCapacity
                if frameIntervalCount < Self.windowCapacity {
                    frameIntervalCount += 1
                }
            }
        }
        lastPresentedTime = presentedTime
        telemetryLock.unlock()
    }

    private func recordCompletedMetrics(gpuMs: Double, cpuEncodeMs: Double) {
        onCompletedSample?(gpuMs, cpuEncodeMs)

        telemetryLock.lock()
        if gpuMs > 0 {
            gpuTimesMs[gpuWriteIdx] = gpuMs
            gpuWriteIdx = (gpuWriteIdx + 1) % Self.windowCapacity
            if gpuCount < Self.windowCapacity {
                gpuCount += 1
            }
        }
        if cpuEncodeMs >= 0 {
            cpuEncodeTimesMs[cpuWriteIdx] = cpuEncodeMs
            cpuWriteIdx = (cpuWriteIdx + 1) % Self.windowCapacity
            if cpuCount < Self.windowCapacity {
                cpuCount += 1
            }
        }
        telemetryLock.unlock()
    }

    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let clampedQ = min(1.0, max(0.0, q))
        let pos = clampedQ * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = min(sorted.count - 1, Int(ceil(pos)))
        if lo == hi { return sorted[lo] }
        let frac = pos - Double(lo)
        return sorted[lo] + (sorted[hi] - sorted[lo]) * frac
    }
}
