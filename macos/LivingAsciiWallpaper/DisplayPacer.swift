import Foundation
import os
import QuartzCore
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
        _ onPresented: ((Double) -> Void)?,
        _ onComplete: @escaping (_ gpuMs: Double, _ cpuEncodeMs: Double, _ completedTime: Double) -> Void
    ) -> Bool

    let renderQueue: DispatchQueue
    private var maxInFlight: Int
    private var inFlightSemaphore: DispatchSemaphore

    private let hostFrequency = CVGetHostClockFrequency()
    private var timer: DispatchSourceTimer?
    private var displayLink: CVDisplayLink?
    private var isRunning: Bool = false

    private let stateLock = OSAllocatedUnfairLock()
    private var loopSeconds: Double = 12.0
    private var frameCount: Int = 720
    private var anchorSec: Double = 0
    private var lastSubmittedFrame: Int = -1
    private var isEncoding: Bool = false
    private var currentDisplayID: CGDirectDisplayID = CGMainDisplayID()
    private var renderHandler: RenderHandler?

    private let telemetryLock = OSAllocatedUnfairLock()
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
        timer?.cancel()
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

    func updateMaxInFlight(_ count: Int) {
        precondition(!isRunning)
        let limit = max(1, count)
        if maxInFlight != limit {
            maxInFlight = limit
            inFlightSemaphore = DispatchSemaphore(value: limit)
        }
    }

    private var useTimer: Bool {
        let fps = Double(frameCount) / loopSeconds
        guard fps <= 30.5, onPresentedSample == nil else { return false }
        let refresh = CGDisplayCopyDisplayMode(currentDisplayID)?.refreshRate ?? 0
        return (refresh > 0 ? refresh : 60) >= fps + 10
    }

    func updateDisplay(_ displayID: CGDirectDisplayID) {
        currentDisplayID = displayID
        if isRunning && useTimer != (timer != nil) {
            stopAndDrain()
            start()
        } else if let link = displayLink {
            CVDisplayLinkSetCurrentCGDisplay(link, displayID)
        }
    }

    func start() {
        if isRunning { return }
        stateLock.withLock {
            anchorSec = 0
            lastSubmittedFrame = -1
        }
        telemetryLock.withLock { lastPresentedTime = 0 }

        if useTimer {
            displayLink = nil
            let source = DispatchSource.makeTimerSource(queue: renderQueue)
            let interval = loopSeconds / Double(frameCount)
            source.setEventHandler { [weak self] in
                self?.tick(at: CACurrentMediaTime(), displayHz: nil)
            }
            source.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
            timer = source
            isRunning = true
            source.resume()
            return
        }

        if displayLink == nil {
            var linkRef: CVDisplayLink?
            let status = CVDisplayLinkCreateWithActiveCGDisplays(&linkRef)
            guard status == kCVReturnSuccess, let link = linkRef else { return }
            CVDisplayLinkSetCurrentCGDisplay(link, currentDisplayID)

            let userInfo = Unmanaged.passUnretained(self).toOpaque()
            CVDisplayLinkSetOutputCallback(link, { _, _, inOutputTime, _, _, userInfo -> CVReturn in
                guard let userInfo else { return kCVReturnSuccess }
                let pacer = Unmanaged<DisplayPacer>.fromOpaque(userInfo).takeUnretainedValue()
                pacer.handleDisplayLinkTick(outputTime: inOutputTime.pointee)
                return kCVReturnSuccess
            }, userInfo)
            self.displayLink = link
        }

        if let link = displayLink {
            isRunning = CVDisplayLinkStart(link) == kCVReturnSuccess
        }
    }

    func stopAndDrain() {
        timer?.cancel()
        timer = nil
        if let link = displayLink, isRunning { CVDisplayLinkStop(link) }
        isRunning = false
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
        let hostTime = outputTime.hostTime != 0 ? outputTime.hostTime : CVGetCurrentHostTime()
        let refresh = outputTime.videoRefreshPeriod > 0 && outputTime.videoTimeScale > 0
            ? Double(outputTime.videoTimeScale) / Double(outputTime.videoRefreshPeriod) : 60
        tick(at: Double(hostTime) / hostFrequency, displayHz: refresh)
    }

    private func tick(at time: Double, displayHz: Double?) {
        stateLock.lock()
        if anchorSec == 0 { anchorSec = time }
        let fps = Double(frameCount) / loopSeconds
        let targetFrame: Int
        if let displayHz, abs(fps - displayHz) < 1.5 {
            // Lock 1:1 to hardware VSync to prevent sub-Hz beat frame skips.
            targetFrame = (lastSubmittedFrame + 1) % frameCount
        } else {
            let elapsed = max(0, time - anchorSec)
            // Round timer jitter to the nearest scheduled tick, including after missed deadlines.
            let bias = displayHz == nil ? 0.5 : 0.125
            targetFrame = Int(elapsed * fps + bias) % frameCount
        }
        guard targetFrame != lastSubmittedFrame, !isEncoding, let handler = renderHandler,
              inFlightSemaphore.wait(timeout: .now()) == .success else {
            stateLock.unlock()
            return
        }
        isEncoding = true
        lastSubmittedFrame = targetFrame
        stateLock.unlock()

        if displayHz == nil {
            submit(targetFrame, using: handler)
        } else {
            renderQueue.async { [weak self] in self?.submit(targetFrame, using: handler) }
        }
    }

    private func submit(_ frame: Int, using handler: RenderHandler) {
        let collectPresentation = onPresentedSample != nil
        let presented: ((Double) -> Void)? = collectPresentation ? { [weak self] time in
            guard let self else { return }
            self.onPresentedSample?(time)
            self.telemetryLock.withLock { self.recordFrameTime(time) }
        } : nil
        let submitted = handler(frame, presented) { [weak self] gpuMs, cpuEncodeMs, completedTime in
            guard let self else { return }
            self.onCompletedSample?(gpuMs, cpuEncodeMs)
            self.telemetryLock.withLock {
                if !collectPresentation {
                    self.recordFrameTime(completedTime > 0 ? completedTime : CACurrentMediaTime())
                }
                self.recordCompletedMetrics(gpuMs: gpuMs, cpuEncodeMs: cpuEncodeMs)
            }
            self.inFlightSemaphore.signal()
        }
        stateLock.withLock { isEncoding = false }
        if !submitted { inFlightSemaphore.signal() }
    }

    private func recordFrameTime(_ presentedTime: Double) {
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
    }

    private func recordCompletedMetrics(gpuMs: Double, cpuEncodeMs: Double) {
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
