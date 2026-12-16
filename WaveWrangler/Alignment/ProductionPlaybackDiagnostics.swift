import Foundation
import OSLog
import Synchronization
import WWMix

/// One startup, with numeric timings only. Cached PCM is evidence, never source authorization.
final class ProductionPlaybackStartup: Sendable {
    enum Mode: String, Sendable { case source, mix }
    enum Stage: String, CaseIterable, Sendable {
        case composition, retirement, stateCapture, recipe, processor, prefetch, consumer, rawReserve, validation, output
    }
    enum Check: String, CaseIterable, Sendable {
        case resolution, witness, format, ledger, identity, map, supplemental, dialogue
    }

    struct Snapshot: Sendable {
        var stages: [Stage: Duration] = [:]
        var elapsed: Duration?
        var lead: Duration?
        var reusedProcessor = false
        var transferredChain = false
        var cachedWindows = 0
        var checks: [Check: (count: Int, time: Duration)] = [:]
        var reusedDialogueFrames = 0
        fileprivate var outputStarted: ContinuousClock.Instant?
    }

    private let started = ContinuousClock.now
    private let state = Mutex(Snapshot())
    private static let logger = Logger(subsystem: "com.brandonmartinez.wavewrangler", category: "AudioPlayback")

    var snapshot: Snapshot { state.withLock { $0 } }

    func record(_ stage: Stage, since start: ContinuousClock.Instant) {
        state.withLock { $0.stages[stage, default: .zero] += start.duration(to: .now) }
    }

    func reusedProcessor() { state.withLock { $0.reusedProcessor = true } }
    func transferredChain() { state.withLock { $0.transferredChain = true } }
    func reusedWindow() { state.withLock { if $0.elapsed == nil { $0.cachedWindows += 1 } } }
    func reusedDialogue(_ count: Int) { state.withLock { if $0.elapsed == nil { $0.reusedDialogueFrames += count } } }
    func checked(_ check: Check, since start: ContinuousClock.Instant) {
        let duration = start.duration(to: .now)
        state.withLock {
            guard $0.elapsed == nil else { return }
            $0.checks[check, default: (0, .zero)].count += 1
            $0.checks[check, default: (0, .zero)].time += duration
        }
    }
    func beginOutput() { state.withLock { $0.outputStarted = .now } }

    func reportStarted(mode: Mode, lead: Double) {
        let report: Snapshot? = state.withLock {
            guard $0.elapsed == nil else { return nil }
            if let start = $0.outputStarted { $0.stages[.output] = start.duration(to: .now) }
            $0.elapsed = started.duration(to: .now)
            $0.lead = .seconds(lead)
            return $0
        }
        guard let report else { return }
        let stages = Stage.allCases.map {
            "\($0.rawValue)Ms=\(ProductionPlaybackDiagnostics.milliseconds(report.stages[$0] ?? .zero))"
        }.joined(separator: " ")
        Self.logger.info("WWAUDIO_STARTUP mode=\(mode.rawValue, privacy: .public) elapsedMs=\(ProductionPlaybackDiagnostics.milliseconds(report.elapsed ?? .zero), privacy: .public) leadMs=\(lead * 1000) warmProcessor=\(report.reusedProcessor) transferredChain=\(report.transferredChain) cachedWindows=\(report.cachedWindows) \(stages, privacy: .public)")
        let checks = Check.allCases.compactMap { check -> String? in
            guard let item = report.checks[check] else { return nil }
            return "\(check.rawValue)(n=\(item.count),ms=\(ProductionPlaybackDiagnostics.milliseconds(item.time)))"
        }.joined(separator: " ")
        Self.logger.info("WWAUDIO_CHECKS mode=\(mode.rawValue, privacy: .public) reusedDialogueFrames=\(report.reusedDialogueFrames) \(checks, privacy: .public)")
    }

    static func reportCut(started: ContinuousClock.Instant, detail: Bool, tracks: Int, covered: Int) {
        let elapsed = ProductionPlaybackDiagnostics.milliseconds(started.duration(to: .now))
        logger.info("WWWAVEFORM_CUT detail=\(detail) elapsedMs=\(elapsed, privacy: .public) tracks=\(tracks) indexed=\(covered)")
    }

    static func reportPreviewDraw(started: ContinuousClock.Instant, pixels: Int, columns: Int) {
        let elapsed = ProductionPlaybackDiagnostics.milliseconds(started.duration(to: .now))
        logger.info("WWWAVEFORM_DRAW elapsedMs=\(elapsed, privacy: .public) pixels=\(pixels) columns=\(columns)")
    }
}

/// Bounded numeric evidence only; never retains audio, source identifiers, paths, or vendor state.
final class ProductionPlaybackDiagnostics: Sendable {
    enum Stage: String, CaseIterable, Sendable {
        case source, sourceWait, validation, controls, dsp, enqueue, refillWait, wakeDelay, deviceClock
    }

    struct Timing: Sendable {
        var count = 0
        var last: Duration = .zero
        var longest: Duration = .zero
        var started: ContinuousClock.Instant?
    }

    struct Snapshot: Sendable {
        let timings: [Stage: Timing]
        let queuedRawWindows: Int
        let preparedRawWindows: Int
        let minimumBufferedFrames: Int64?
        let lowWaterCrossings: Int
    }

    private struct State {
        var timings = Dictionary(uniqueKeysWithValues: Stage.allCases.map { ($0, Timing()) })
        var queuedRawWindows = 0
        var preparedRawWindows = 0
        var reportedUnderrun = false
        var minimumBufferedFrames: Int64?
        var lowWaterCrossings = 0
        var belowLowWater = false
    }

    private static let logger = Logger(subsystem: "com.brandonmartinez.wavewrangler", category: "AudioPlayback")
    private let state = Mutex(State())
    private let processor: MixerProcessingDiagnostics?
    let startup: ProductionPlaybackStartup?

    init(processor: MixerProcessingDiagnostics? = nil, startup: ProductionPlaybackStartup? = nil) {
        self.processor = processor
        self.startup = startup
    }

    func begin(_ stage: Stage, at now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        state.withLock { $0.timings[stage]?.started = now }
        return now
    }

    func end(_ stage: Stage, since start: ContinuousClock.Instant, at now: ContinuousClock.Instant = .now) {
        state.withLock {
            var timing = $0.timings[stage] ?? Timing()
            timing.count += 1
            timing.last = max(.zero, start.duration(to: now))
            timing.longest = max(timing.longest, timing.last)
            if timing.started == start { timing.started = nil }
            $0.timings[stage] = timing
        }
    }

    func measure<T>(_ stage: Stage, operation: () throws -> T) rethrows -> T {
        let start = begin(stage)
        defer { end(stage, since: start) }
        return try operation()
    }

    func measureAsync<T: Sendable>(
        _ stage: Stage, operation: @Sendable () async throws -> T
    ) async rethrows -> T {
        let start = begin(stage)
        defer { end(stage, since: start) }
        return try await operation()
    }

    func recordWakeDelay(since start: ContinuousClock.Instant, requested: Duration,
                         at now: ContinuousClock.Instant = .now) {
        let delayedStart = start.advanced(by: requested)
        end(.wakeDelay, since: delayedStart, at: now)
    }

    func preparedRawWindow(queued: Int) {
        state.withLock {
            $0.preparedRawWindows += 1
            $0.queuedRawWindows = queued
        }
    }

    func rawQueueChanged(count: Int) { state.withLock { $0.queuedRawWindows = count } }

    func recordBufferedFrames(_ frames: Int64) {
        state.withLock {
            let frames = max(0, frames)
            $0.minimumBufferedFrames = min($0.minimumBufferedFrames ?? frames, frames)
            let below = frames <= MixerLiveTiming.refillLowWaterFrames
            if below && !$0.belowLowWater { $0.lowWaterCrossings += 1 }
            $0.belowLowWater = below
        }
    }

    var snapshot: Snapshot {
        state.withLock {
            Snapshot(timings: $0.timings, queuedRawWindows: $0.queuedRawWindows,
                     preparedRawWindows: $0.preparedRawWindows,
                     minimumBufferedFrames: $0.minimumBufferedFrames, lowWaterCrossings: $0.lowWaterCrossings)
        }
    }

    func reportUnderrun(scheduledFrames: Int64, consumedFrames: Int64, appendGap: Duration,
                        at now: ContinuousClock.Instant = .now) {
        guard let report = takeUnderrunReport(scheduledFrames: scheduledFrames, consumedFrames: consumedFrames,
                                              appendGap: appendGap, at: now) else { return }
        Self.logger.error("\(report, privacy: .public)")
    }

    func takeUnderrunReport(scheduledFrames: Int64, consumedFrames: Int64, appendGap: Duration,
                            at now: ContinuousClock.Instant = .now) -> String? {
        let captured: Snapshot? = state.withLock {
            guard !$0.reportedUnderrun else { return nil }
            $0.reportedUnderrun = true
            return Snapshot(timings: $0.timings, queuedRawWindows: $0.queuedRawWindows,
                            preparedRawWindows: $0.preparedRawWindows,
                            minimumBufferedFrames: $0.minimumBufferedFrames, lowWaterCrossings: $0.lowWaterCrossings)
        }
        guard let captured else { return nil }
        let stages = Stage.allCases.map { stage in
            let timing = captured.timings[stage] ?? Timing()
            let active = timing.started.map { max(.zero, $0.duration(to: now)) } ?? .zero
            return "\(stage.rawValue)(n=\(timing.count),lastMs=\(Self.milliseconds(timing.last)),maxMs=\(Self.milliseconds(timing.longest)),activeMs=\(Self.milliseconds(active)))"
        }.joined(separator: " ")
        let processorTimings = processor?.snapshot ?? [:]
        let processorStages = MixerProcessingDiagnostics.Stage.allCases.map { stage in
            guard let timing = processorTimings[stage] else { return "\(stage.rawValue)(n=0)" }
            let active = timing.started.map { max(.zero, $0.duration(to: now)) } ?? .zero
            return "\(stage.rawValue)(n=\(timing.count),lastMs=\(Self.milliseconds(timing.last)),maxMs=\(Self.milliseconds(timing.longest)),activeMs=\(Self.milliseconds(active)))"
        }.joined(separator: " ")
        let minimum = captured.minimumBufferedFrames.map(String.init) ?? "unobserved"
        return "WWAUDIO_UNDERRUN v=2 scheduledFrames=\(scheduledFrames) consumedFrames=\(consumedFrames) appendGapMs=\(Self.milliseconds(appendGap)) rawQueued=\(captured.queuedRawWindows) rawPrepared=\(captured.preparedRawWindows) minBufferedFrames=\(minimum) lowWaterCrossings=\(captured.lowWaterCrossings) \(stages) \(processorStages)"
    }

    fileprivate static func milliseconds(_ duration: Duration) -> String {
        let parts = duration.components
        return String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"),
                      Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15)
    }
}
