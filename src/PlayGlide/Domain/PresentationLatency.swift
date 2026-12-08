import CoreMedia
import Foundation

/// An original video's source PTS paired with its actual display time, never its processing deadline.
struct AudioVideoAnchor: Sendable {
    let time: CMTime
    let hostTime: Double
    let revision: UInt64

    func mediaTime(at host: Double) -> CMTime {
        CMTimeAdd(time, CMTime(seconds: host - hostTime, preferredTimescale: 1_000_000_000))
    }
}

/// Capture timestamps remain rational. Payloads are owned by the caller's actor/lock.
struct AudioBufferQueue<Payload> {
    struct Entry {
        let sequence: Int64
        let time: CMTime
        let end: CMTime
        let payload: Payload
    }
    private(set) var entries: [Entry] = []
    private(set) var lastGapSeconds: Double = 0
    private var sequence: Int64 = 0
    private var previousEnd: CMTime?
    let capacity: Int
    let maximumDuration: Double

    init(capacity: Int = 64, maximumDuration: Double = 0.35) {
        self.capacity = max(1, capacity)
        self.maximumDuration = maximumDuration
    }

    /// A discontinuity invalidates already-scheduled audio as well as the local queue.
    /// When `committedBeforeSequence` is provided, evicting already-enqueued history (`entry.sequence < committedBeforeSequence`)
    /// is accounted under `evictedHistory` instead of `dropped` so true unplayed overflow remains visible.
    mutating func append(
        time: CMTime, duration: CMTime, payload: Payload, negativeJitterTolerance: Double = 0.000_001,
        committedBeforeSequence: Int64? = nil
    ) -> (accepted: Bool, reset: Bool, dropped: Int, evictedHistory: Int) {
        guard time.isNumeric, duration.isNumeric, time.seconds >= 0,
            duration.seconds > 0, duration.seconds <= 0.1
        else { return (false, false, 1, 0) }
        let end = CMTimeAdd(time, duration)
        let gap = previousEnd.map { CMTimeSubtract(time, $0).seconds } ?? 0
        lastGapSeconds = gap
        let reset = gap < -max(0.000_001, negativeJitterTolerance) || gap > 0.25
        var dropped = 0
        var evictedHistory = 0
        if reset {
            if let committedBeforeSequence {
                for entry in entries {
                    if entry.sequence < committedBeforeSequence {
                        evictedHistory += 1
                    } else {
                        dropped += 1
                    }
                }
            } else {
                dropped = entries.count
            }
            entries.removeAll(keepingCapacity: true)
        }
        entries.append(Entry(sequence: sequence, time: time, end: end, payload: payload))
        sequence += 1
        previousEnd = end
        while entries.count > capacity
            || (entries.count > 1 && CMTimeSubtract(end, entries[0].time).seconds > maximumDuration)
        {
            let removed = entries.removeFirst()
            if let committedBeforeSequence, removed.sequence < committedBeforeSequence {
                evictedHistory += 1
            } else {
                dropped += 1
            }
        }
        return (true, reset, dropped, evictedHistory)
    }

    func contains(_ time: CMTime) -> Bool {
        entries.contains { CMTimeCompare($0.time, time) <= 0 && CMTimeCompare(time, $0.end) < 0 }
    }

    mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
        previousEnd = nil
    }
}

/// Small errors slew the audio clock; discontinuities seek and discard pending renderer audio.
/// The caller supplies the renderer time, so this policy is testable without audio hardware.
struct AudioSyncController: Sendable {
    enum Action: Equatable {
        case none, pause
        case align(time: CMTime, hostTime: Double)
        case rate(Float)
    }
    private(set) var revision: UInt64?
    private(set) var errorSeconds: Double?
    private(set) var filteredErrorSeconds: Double?
    private(set) var rate: Float = 0
    private var lastAdjustment = -Double.infinity
    private var lastSampleHost = -Double.infinity
    private var appliedOffsetSeconds = 0.0
    static let startLead = 0.02
    /// `MTLDrawable.presentedTime` can report the imminent display scanout slightly ahead of `now`.
    static let futureAnchorTolerance = 0.05
    /// Low-pass time constant suppressing scanout quantization (±8.33 ms) and transient video reset dips.
    static let errorSmoothingSeconds = 1.5
    static let minManualOffsetSeconds = -0.1
    static let maxManualOffsetSeconds = 0.2

    mutating func update(
        anchor: AudioVideoAnchor?, playbackTime: CMTime, now: Double, offsetSeconds: Double = 0,
        preventSpeedup: Bool = false,
        slewEntryThreshold: Double = 0.015,
        slewExitThreshold: Double = 0.004,
        canAlign: @autoclosure () -> Bool = true
    ) -> Action {
        guard let anchor, now.isFinite, anchor.time.isNumeric, anchor.hostTime.isFinite,
            anchor.hostTime - now <= Self.futureAnchorTolerance, anchor.time.seconds >= 0
        else {
            let wasRunning = revision != nil
            self = AudioSyncController()
            return wasRunning ? .pause : .none
        }
        let clampedOffset =
            offsetSeconds.isFinite
            ? min(Self.maxManualOffsetSeconds, max(Self.minManualOffsetSeconds, offsetSeconds)) : 0
        let offsetTime = CMTime(seconds: clampedOffset, preferredTimescale: 1_000_000_000)
        let target = CMTimeSubtract(anchor.mediaTime(at: now), offsetTime)
        guard target.isNumeric, target.seconds >= 0 else { return .none }
        let error = playbackTime.isNumeric ? CMTimeSubtract(playbackTime, target).seconds : Double.infinity
        errorSeconds = error.isFinite ? error : nil
        let needsInitialAlign = revision != anchor.revision || !error.isFinite
        let offsetChanged = !needsInitialAlign && abs(clampedOffset - appliedOffsetSeconds) >= 0.005
        if !needsInitialAlign {
            if now > lastSampleHost {
                let dt = now - lastSampleHost
                lastSampleHost = now
                let previous = filteredErrorSeconds ?? 0
                let alpha = 1 - exp(-dt / Self.errorSmoothingSeconds)
                filteredErrorSeconds = previous + alpha * (error - previous)
            } else if filteredErrorSeconds == nil {
                filteredErrorSeconds = error
            }
        }
        let smoothed = filteredErrorSeconds ?? error
        // Flush and realign on timeline discontinuities, user sync offset shifts, catastrophic jumps (> 250 ms),
        // or sustained drift (> 150 ms) — never on transient video reset latency dips (30–80 ms) on a shared clock.
        if needsInitialAlign || offsetChanged || abs(error) > 0.25 || abs(smoothed) > 0.15 {
            guard canAlign() else {
                // Keep steady playback alive if a manual offset push temporarily exceeds buffered audio headroom.
                if offsetChanged && abs(error) <= 0.25 && abs(smoothed) <= 0.15 { return .none }
                let wasRunning = revision != nil
                self = AudioSyncController()
                return wasRunning ? .pause : .none
            }
            errorSeconds = nil
            filteredErrorSeconds = 0
            revision = anchor.revision
            appliedOffsetSeconds = clampedOffset
            rate = 1
            let startHost = now + Self.startLead
            lastAdjustment = startHost
            lastSampleHost = startHost
            return .align(time: CMTimeSubtract(anchor.mediaTime(at: startHost), offsetTime), hostTime: startHost)
        }
        guard now - lastAdjustment >= 1.5 else { return .none }
        let corrected: Float
        if abs(smoothed) <= slewExitThreshold || (rate == 1 && abs(smoothed) <= slewEntryThreshold) {
            corrected = 1
        } else {
            let rawCorrected = Float(1 - min(0.005, max(-0.005, smoothed / 2)))
            corrected = preventSpeedup && rawCorrected > 1 ? 1 : rawCorrected
        }
        guard corrected == 1 ? rate != 1 : abs(corrected - rate) >= 0.001 else { return .none }
        rate = corrected
        lastAdjustment = now
        return .rate(corrected)
    }
}

struct GeneratedDiscardTiming: Sendable {
    let sequence: Int64
    let discardedAt: Double
    let readyLateMilliseconds: Double
    let queuedMilliseconds: Double
    let discardLateMilliseconds: Double
}

enum PipelinePressure: Sendable, Equatable {
    case warmingUp, normal, processing, inputCadence, presentation

    var isWarning: Bool { self == .processing || self == .inputCadence || self == .presentation }
    var message: AppText {
        switch self {
        case .warmingUp: AppText("正在预热并建立内容节奏，请稍候观察。", "The pipeline is warming up and detecting the source cadence.")
        case .normal:
            AppText(
                "速率为最近5秒均值；处理耗时不是端到端延迟。",
                "Frame rates are averages over the last five seconds. Processing time covers detection and interpolation."
            )
        case .processing:
            AppText("处理速度跟不上输入，请尝试降低采集分辨率。", "Processing is falling behind. Try a lower capture resolution.")
        case .inputCadence:
            AppText("输入帧率不稳定，请检查信号源的输出设置。", "The input frame rate is unstable. Check the source's output settings.")
        case .presentation:
            AppText(
                "画面呈现不稳定，可尝试切换补帧档位或降低采集分辨率。",
                "Presentation is uneven. Try a different interpolation quality or a lower capture resolution.")
        }
    }
}

struct PipelinePressureMonitor: Sendable {
    private struct Sample: Sendable {
        let time: Double
        let ingress: Int
        let cadence: Int
        let expired: Int
    }
    private var samples: [Sample] = []
    private var startedAt: Double?
    private var pressureSince: Double?
    private var calmSince: Double?
    private var lastProcessed: Int?
    private var lastProgressAt = 0.0
    private(set) var state = PipelinePressure.warmingUp
    private(set) var recentReplacements = 0

    mutating func update(
        now: Double, interval: Double, processing: [Double], processed: Int, ingress: Int,
        cadence: Int, expired: Int, held: Bool
    ) -> PipelinePressure {
        let windowCount = interval.isFinite && interval > 0 ? max(8, min(120, Int(2 / interval))) : 0
        let mean: Double
        if windowCount > 0, !processing.isEmpty {
            let costs = processing.suffix(windowCount)
            mean = costs.reduce(0, +) / Double(costs.count)
        } else {
            mean = 0
        }
        return update(
            now: now, interval: interval, processingCount: processing.count, processingMean: mean,
            processed: processed, ingress: ingress, cadence: cadence, expired: expired, held: held)
    }

    mutating func update(
        now: Double, interval: Double, processingCount: Int, processingMean: Double, processed: Int, ingress: Int,
        cadence: Int, expired: Int, held: Bool
    ) -> PipelinePressure {
        if startedAt == nil { startedAt = now }
        if lastProcessed != processed {
            lastProcessed = processed
            lastProgressAt = now
        }
        samples.append(Sample(time: now, ingress: ingress, cadence: cadence, expired: expired))
        while samples.count > 1 && samples[1].time <= now - 2 { samples.removeFirst() }
        if samples.count > 32 { samples.removeFirst(samples.count - 32) }
        let before = samples[0]
        recentReplacements = max(0, ingress - before.ingress)
        if held {
            state = .processing
            pressureSince = now
            calmSince = nil
            return state
        }
        guard now - (startedAt ?? now) >= 3, interval.isFinite, interval > 0, processingCount >= 16 else {
            state = .warmingUp
            return state
        }
        let candidate: PipelinePressure
        if now - lastProgressAt <= 2 && processingMean > interval * 1000 * 1.05 {
            candidate = .processing
        } else if cadence - before.cadence >= 2 {
            candidate = .inputCadence
        } else if expired - before.expired >= 2 {
            candidate = .presentation
        } else {
            candidate = .normal
        }
        if candidate.isWarning {
            calmSince = nil
            if pressureSince == nil { pressureSince = now }
            if now - (pressureSince ?? now) >= 1 { state = candidate }
        } else {
            pressureSince = nil
            if !state.isWarning { state = .normal }
            if calmSince == nil { calmSince = now }
            if now - (calmSince ?? now) >= 2 { state = .normal }
        }
        return state
    }
}

/// A bounded window of elapsed times in milliseconds.
struct PresentationLatency: Sendable {
    private var storage: [Double] = []
    private var next = 0
    let capacity: Int
    init(capacity: Int = 600) { self.capacity = max(1, capacity) }
    var count: Int { storage.count }
    var isEmpty: Bool { storage.isEmpty }
    var samples: [Double] {
        guard next > 0 else { return storage }
        return Array(storage[next...] + storage[..<next])
    }
    /// Copies raw sample values into a fresh buffer without incrementing `storage`'s copy-on-write refcount.
    func copyRawSamples() -> [Double] {
        guard !storage.isEmpty else { return [] }
        var copy: [Double] = []
        copy.reserveCapacity(storage.count)
        copy.append(contentsOf: storage)
        return copy
    }
    /// Computes the sample count and arithmetic mean of the most recent `windowSamples` entries without allocation.
    func recentWindowSummary(windowSamples: Int) -> (count: Int, mean: Double) {
        let totalCount = storage.count
        guard totalCount > 0, windowSamples > 0 else { return (totalCount, 0) }
        let sampleCount = min(totalCount, windowSamples)
        var sum = 0.0
        if totalCount < capacity {
            for index in (totalCount - sampleCount)..<totalCount {
                sum += storage[index]
            }
        } else {
            for offset in 0..<sampleCount {
                let index = (next - 1 - offset + capacity) % capacity
                sum += storage[index]
            }
        }
        return (totalCount, sum / Double(sampleCount))
    }
    mutating func record(capturedAt: Double, presentedAt: Double) {
        guard capturedAt.isFinite, presentedAt.isFinite, capturedAt > 0, presentedAt >= capturedAt else { return }
        record(seconds: presentedAt - capturedAt)
    }
    mutating func record(seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        let milliseconds = seconds * 1000
        if storage.count < capacity {
            storage.append(milliseconds)
        } else {
            storage[next] = milliseconds
            next += 1
            if next == capacity { next = 0 }
        }
    }
    func percentiles() -> (p50: Double, p95: Double, p99: Double)? {
        guard !isEmpty else { return nil }
        return Self.percentiles(from: storage)
    }
    static func percentiles(from values: [Double]) -> (p50: Double, p95: Double, p99: Double)? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let last = Double(sorted.count - 1)
        return (
            p50: sorted[Int(last * 0.5)],
            p95: sorted[Int(last * 0.95)],
            p99: sorted[Int(last * 0.99)]
        )
    }
    var p50: Double? { percentile(0.5) }
    var p95: Double? { percentile(0.95) }
    var p99: Double? { percentile(0.99) }
    private func percentile(_ fraction: Double) -> Double? {
        guard !isEmpty else { return nil }
        let sorted = storage.sorted()
        return sorted[Int(Double(sorted.count - 1) * fraction)]
    }
}

/// Maps source PTS onto the callback clock without changing either endpoint's media timestamp.
/// A single late callback does not move the presentation phase; two agree on a clock jump.
struct CaptureClock: Sendable {
    static let decoupleTransportFloor =
        ProcessInfo.processInfo.environment["PLAYGLIDE_CLOCK_TRANSPORT_FLOOR"] != "0"
    /// Use asymmetric lower-envelope tracking (fast downward attack, slow upward release) to lock onto
    /// the zero-queue arrival floor under one-sided UVC burst sawtooth (`PLAYGLIDE_CLOCK_LOWER_ENVELOPE=1`).
    static let lowerEnvelopeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_CLOCK_LOWER_ENVELOPE"] == "1"
    /// Rebase `CaptureClock` seamlessly when `ContentCadence` expires an unclosed `phaseSlipOffset`
    /// back to raw PTS on a normal content interval (`PLAYGLIDE_SLIP_EXPIRY_REBASE=0` opts out for A/B).
    static let slipExpiryRebaseEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SLIP_EXPIRY_REBASE"] != "0"
    private static let lockWarmupSamples = 60
    private static let transportJitterFloor = 0.011
    private let tracksLowerEnvelope: Bool
    private let filtersOutlierJitter: Bool
    private var offset: Double?
    private var drift = 0.0
    private var outside = 0.0
    private var previousPTS: Double?
    private var lockedSamples = 0
    private(set) var jitter = 0.0

    init(
        tracksLowerEnvelope: Bool = CaptureClock.lowerEnvelopeEnabled,
        filtersOutlierJitter: Bool = DrawableSelectionBudget.budgetSpikeCapEnabled
    ) {
        self.tracksLowerEnvelope = tracksLowerEnvelope
        self.filtersOutlierJitter = filtersOutlierJitter
    }

    /// Applies the conjugate coordinate shift `-deltaPTS` to `offset` when `ContentCadence` expires a
    /// synthetic `phaseSlipOffset` (`pacedPTS += deltaPTS`) without a wall-clock arrival discontinuity,
    /// keeping `anchor = pacedPTS + offset`, `lockedSamples`, `drift`, and learned `jitter` continuous.
    mutating func rebase(ptsShift deltaPTS: Double) {
        guard deltaPTS.isFinite, deltaPTS != 0, let currentOffset = offset else { return }
        offset = currentOffset - deltaPTS
        outside = 0
    }

    mutating func anchor(pts: Double, arrival: Double, interval: Double) -> Double {
        guard pts.isFinite, arrival.isFinite, interval.isFinite, interval > 0 else { return arrival }
        let measured = arrival - pts
        let discontinuity = previousPTS.map { pts <= $0 || pts - $0 > 0.25 } ?? true
        previousPTS = pts
        guard let offset, !discontinuity else {
            self.offset = measured
            drift = 0
            outside = 0
            lockedSamples = 0
            jitter = 0
            return arrival
        }
        let error = measured - offset
        if !filtersOutlierJitter {
            jitter += 0.05 * (abs(error) - jitter)
        }
        let outlierThreshold =
            Self.decoupleTransportFloor ? Self.transportJitterFloor : min(Self.transportJitterFloor, interval / 3)
        if abs(error) > outlierThreshold {
            let consistent = error * outside > 0 && abs(error - outside) <= max(0.002, interval / 10)
            if consistent || abs(error) > 0.25 {
                self.offset = measured
                drift = 0
                outside = 0
                lockedSamples = 0
                if filtersOutlierJitter {
                    jitter = 0
                }
                return arrival
            }
            outside = error
        } else {
            outside = 0
            if filtersOutlierJitter {
                jitter += 0.05 * (abs(error) - jitter)
            }
            // Converge quickly on startup/reset, then tighten loop bandwidth so periodic capture-card
            // USB delivery sawtooth (~±7.5 ms every ~233 ms) does not wobble deadlines across refresh slots.
            let locked = lockedSamples >= Self.lockWarmupSamples
            let offsetGain: Double
            let driftGain: Double
            if tracksLowerEnvelope {
                if error < 0 {
                    offsetGain = locked ? 0.20 : 0.45
                    driftGain = locked ? 0.0005 : 0.002
                } else {
                    offsetGain = locked ? 0.004 : 0.02
                    driftGain = locked ? 0.0001 : 0.0008
                }
            } else {
                offsetGain = locked ? 0.025 : 0.1
                driftGain = locked ? 0.0003 : 0.0025
            }
            self.offset = offset + offsetGain * error + drift
            drift = min(interval * 0.002, max(-interval * 0.002, drift + driftGain * error))
            if !locked { lockedSamples += 1 }
        }
        return pts + (self.offset ?? measured)
    }
}

struct DrawableSelectionBudget {
    /// Include completed Metal GPU execution duration in the late-selection submission budget
    /// (`PLAYGLIDE_BUDGET_GPU_TIME=1` remains opt-in: real PS5 4K@59.94 HDR10 ABBA showed adding GPU time
    /// onto `CAMetalDisplayLink.targetTimestamp` shrinks late-selection wait and regresses `interval p99`).
    static let budgetGPUTimeEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BUDGET_GPU_TIME"] == "1"

    /// Cap transient encoding/GPU spikes in `DrawableSelectionBudget` at `maximumBudget` (6.5 ms) and filter
    /// outlier spikes in `CaptureClock` / `DisplayClock` (`PLAYGLIDE_BUDGET_SPIKE_CAP=0` restores legacy behavior).
    static let budgetSpikeCapEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BUDGET_SPIKE_CAP"] != "0"

    /// Keep 1.8 ms minimum margin before `targetTimestamp` (Direct Metal encode+render takes ~0.3 ms;
    /// `recordEncoding` / `recordGPUExecution` dynamically widen the margin for slower paths) while allowing
    /// up to 6.0 ms late-selection wait on 120 Hz Direct-to-Display scanout.
    private static let minimumBudget = 0.0018
    private static let maximumBudget = 0.0065
    private static let maximumDelay = 0.006
    private static let safetyMargin = 0.0005
    private var cpuEncodingBudget = 0.0
    private var gpuExecutionBudget = 0.0
    private var encodingBudget = minimumBudget
    private let includesGPUTime: Bool
    private let capsSpikes: Bool

    init(
        includesGPUTime: Bool = DrawableSelectionBudget.budgetGPUTimeEnabled,
        capsSpikes: Bool = DrawableSelectionBudget.budgetSpikeCapEnabled
    ) {
        self.includesGPUTime = includesGPUTime
        self.capsSpikes = capsSpikes
    }

    var effectiveBudget: Double { encodingBudget }

    func selectionDelay(now: Double, deadline: Double, refreshInterval: Double? = nil) -> Double {
        guard deadline.isFinite, now.isFinite else { return 0 }
        let cap: Double
        if let refreshInterval, refreshInterval.isFinite, refreshInterval > 0 {
            cap = min(Self.maximumDelay, refreshInterval * 0.45)
        } else {
            cap = Self.maximumDelay
        }
        return max(0, min(cap, deadline - now - encodingBudget))
    }

    /// Forward horizon applied to `DisplayClock.sourceTime` during late selection so frames ready within
    /// the callback's wait window hit the current scanout slot without overlapping sawtooth peak arrivals.
    func selectionAdvance(delay: Double, refreshInterval: Double?) -> Double {
        guard delay.isFinite, delay > 0 else { return 0 }
        let cap = refreshInterval.map { min(0.0028, $0 * 0.34) } ?? 0.0028
        return min(cap, delay * 0.48)
    }

    /// Wakeup-jitter-free forward horizon computed from stable `refreshInterval` and `encodingBudget`
    /// rather than instantaneous `deadline - started`, preventing late callback wakeups from pulling
    /// `DisplayClock.sourceTime` backward and inducing spurious short intervals on 59.94@120Hz.
    func nominalSelectionAdvance(refreshInterval: Double?, fallbackDelay: Double) -> Double {
        let nominalDelay: Double
        if let refreshInterval, refreshInterval.isFinite, refreshInterval > 0 {
            nominalDelay = max(0, min(Self.maximumDelay, refreshInterval - encodingBudget))
        } else {
            nominalDelay = fallbackDelay
        }
        return selectionAdvance(delay: nominalDelay, refreshInterval: refreshInterval)
    }

    mutating func recordEncoding(seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        if includesGPUTime {
            let tracked = capsSpikes ? min(seconds, Self.maximumBudget) : seconds
            cpuEncodingBudget = max(cpuEncodingBudget * 0.95, tracked)
            updateEffectiveBudget()
        } else {
            let next = max(Self.minimumBudget, encodingBudget * 0.95, seconds + Self.safetyMargin)
            encodingBudget = capsSpikes ? min(Self.maximumBudget, next) : next
        }
    }

    mutating func recordGPUExecution(seconds: Double) {
        guard includesGPUTime, seconds.isFinite, seconds >= 0 else { return }
        let tracked = capsSpikes ? min(seconds, Self.maximumBudget) : seconds
        gpuExecutionBudget = max(gpuExecutionBudget * 0.95, tracked)
        updateEffectiveBudget()
    }

    private mutating func updateEffectiveBudget() {
        let combined = cpuEncodingBudget + gpuExecutionBudget + Self.safetyMargin
        encodingBudget = min(Self.maximumBudget, max(Self.minimumBudget, combined))
    }
}

struct LivePairTiming: Sendable {
    static let exactBootstrapEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_BOOTSTRAP_EXACT"] != "0"

    let sequence: Int64
    let sourcePTS: Double
    let anchor: Double
    let interval: Double
    let multiplier: Int
    let probe: Bool
    let evaluate: Bool
    let bootstrap: Bool
    var delay: Double
    var resumesAfterHold = false
    var learnsCaptureBursts = false
    private(set) var requiredDelay = 0.0
    private(set) var outputs = 0

    var outputInterval: Double { interval / Double(multiplier) }

    mutating func frame(pts: Double, ready: Double, bufferedFrames: Double) -> LiveFrameTiming {
        requiredDelay = max(requiredDelay, ready - anchor + sourcePTS - pts)
        if outputs == 0 {
            if bootstrap {
                if Self.exactBootstrapEnabled {
                    let extra = max(0, bufferedFrames - 1) * outputInterval
                    delay = max(delay, requiredDelay + 0.001 + extra)
                } else {
                    delay = max(delay, requiredDelay + outputInterval * bufferedFrames)
                }
            } else if resumesAfterHold {
                // The first native operation after idle can finish later than the old p95.
                let extra = max(0, bufferedFrames - 1) * outputInterval
                delay = max(delay, requiredDelay + 0.001 + extra)
            }
        }
        outputs += 1
        let immediate = !evaluate || probe
        return LiveFrameTiming(
            pair: self, deadline: immediate ? ready : anchor + delay + pts - sourcePTS,
            requiredDelay: requiredDelay, queuePolicy: immediate ? .latest : .ordered)
    }
}

/// Attached to an immutable image, so a later pair cannot change its deadlines or diagnostics.
struct LiveFrameTiming: Sendable {
    let pair: LivePairTiming
    let deadline: Double
    let requiredDelay: Double
    let queuePolicy: FrameTimeline.QueuePolicy
    var immediate: Bool { queuePolicy == .latest }

    func allowingAudioPlayback(pts: Double, mode: PresentationMode) -> LiveFrameTiming {
        var pair = pair
        pair.delay = max(pair.delay, mode.audioVideoDelayFloor(multiplier: pair.multiplier))
        return LiveFrameTiming(
            pair: pair, deadline: max(deadline, pair.anchor + pair.delay + pts - pair.sourcePTS),
            requiredDelay: requiredDelay, queuePolicy: queuePolicy == .latest ? .trimMidpoints : queuePolicy)
    }
}

/// Serial FrameProcessor-owned policy. Only native completion/read-only publication counts as readiness.
struct LivePresentationController: Sendable {
    /// Preserve `CaptureClock` and recent readiness samples on continuous-PTS `cadenceChanged` resets
    /// instead of re-entering cold bootstrap (`PLAYGLIDE_PRESERVE_CONTINUOUS_CLOCK=0` opts out for A/B).
    static let preserveContinuousClockEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PRESERVE_CONTINUOUS_CLOCK"] != "0"

    /// Smoothly decay 1× passthrough scheduling delay toward the cold floor during sustained 60 fps menus
    /// while preserving learned 2× readiness for instant return (`PLAYGLIDE_PASSTHROUGH_DELAY_DECAY=1`).
    static let passthroughDelayDecayEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PASSTHROUGH_DELAY_DECAY"] == "1"

    static let minimumSevereExecution = 0.1
    private static let readinessWindow = 1.0
    private static let decoupledArrivalWindow = 2.0
    private static let decoupledComputeWindow = 4.0
    private static let decoupledSafetyMargin = 0.002
    private static let decoupledBackoffBaseHold = 4.0
    private static let decoupledBackoffMaxHold = 12.0
    private static let decoupledBackoffRecoveryWindow = 6.0
    private static let maximumReadinessHold = 2.0
    private static let minimumReadinessSamples = 8
    private static let passthroughDecayConfirmationFrames = 8

    private struct Sample: Sendable {
        let time: Double
        let required: Double
    }
    private struct WorkSample: Sendable {
        let finished: Double
        let cost: Double
        let budget: Double
        let severe: Bool
    }
    /// Back off shrink cooldown to 2.5–4.0 s when recurring ANE DVFS waves repeatedly trigger re-expansion
    /// within 4 s of shrinking, so `selectedDelay` stops shrinking repeatedly off the same cliff
    /// (`PLAYGLIDE_ADAPTIVE_SHRINK_COOLDOWN=0` restores fixed 0.25 s cooldown for A/B rollback).
    static let adaptiveShrinkCooldownEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ADAPTIVE_SHRINK_COOLDOWN"] != "0"

    /// Prevent transient 720p Adaptive Flow Scale pairs (~3.5 ms VT) from shrinking `selectedDelay` below
    /// the learned 1080p readiness floor (~11.7 ms VT), eliminating multi-pair deadline misses when camera pans
    /// decelerate back to 1080p (`PLAYGLIDE_ADAPTIVE_DELAY_FLOOR=0` opts out for A/B rollback).
    static let adaptiveDelayFloorEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ADAPTIVE_DELAY_FLOOR"] != "0"

    /// Avoid double-counting transport arrival jitter (`2 * clock.jitter`) on top of empirical `p95(requiredDelay)`
    /// by bounding `target` with a decoupled compositional upper bound:
    /// `min(baselineTarget, max(p95 + 2 ms, p98_2s(arrival - anchor) + p98_4s(compute + phase) + 2 ms))`,
    /// with closed-loop AIMD backoff toward `baselineTarget` upon observed `MTLDrawable.presentedTime` misses
    /// relative to `CAMetalDisplayLink.Update.targetPresentationTimestamp`
    /// (`PLAYGLIDE_DECOUPLED_PLAYOUT_BOUND=0` opts out for A/B rollback).
    static let decoupledPlayoutBoundEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_DECOUPLED_PLAYOUT_BOUND"] != "0"

    private var samples: [Sample] = []
    private var arrivalSamples: [Sample] = []
    private var computeSamples: [Sample] = []
    private var fullScaleComputeSamples: [Double] = []
    private var fullScaleComputeFloor = 0.0
    private var observedPresentationMissCount = 0
    private var decoupledBackoffFraction = 0.0
    private var decoupledBackoffHoldUntil = 0.0
    private var decoupledBackoffHoldSeconds = LivePresentationController.decoupledBackoffBaseHold
    private var lastDecoupledBackoffUpdateAt = 0.0
    private var resumeSampleWindow: (oldest: Double, expires: Double)?
    private var needsResumeSeed = false
    private var passthroughActive = false
    private var passthroughDelay: Double?
    private var passthroughFramesSinceStart = 0
    private var selectedDelay = 0.0
    private var fullScaleSamples: [Double] = []
    private var fullScaleRequiredFloor = 0.0
    private var shrinkNotBefore = 0.0
    private var shrinkCooldownSeconds = 0.25
    private var lastShrinkAt: Double?
    private var lastReexpansionAt: Double?
    private var recurringReexpansions = 0
    private var settlingAfterBootstrap = false
    private let adaptiveShrinkCooldown: Bool
    private let adaptiveDelayFloor: Bool
    private let decoupledPlayoutBound: Bool
    private let preservesLongPassthroughHold: Bool
    private var overrunEndedAt: Double?
    private var previousInterval = 0.0
    private var work: [WorkSample] = []
    private var hasWorkInCurrentTiming = false
    private var nextProbe = 0.0
    private var recoveryCosts: [Double] = []
    private var probeBackoff = 1.0
    private(set) var held = false
    private(set) var probes = 0
    private(set) var bypassedPairs = 0
    private(set) var transitions = 0
    private(set) var clock = CaptureClock()
    var sampleCount: Int { samples.count }
    var hasLearnedDelay: Bool { selectedDelay > 0 || passthroughDelay != nil }
    var usesDecoupledPlayoutBound: Bool { decoupledPlayoutBound }
    var currentDecoupledBackoffFraction: Double { decoupledBackoffFraction }

    init(
        adaptiveShrinkCooldown: Bool = LivePresentationController.adaptiveShrinkCooldownEnabled,
        preservesLongPassthroughHold: Bool = ContentCadence.highRefresh120HzHysteresisEnabled,
        adaptiveDelayFloor: Bool = LivePresentationController.adaptiveDelayFloorEnabled,
        decoupledPlayoutBound: Bool = LivePresentationController.decoupledPlayoutBoundEnabled
    ) {
        self.adaptiveShrinkCooldown = adaptiveShrinkCooldown
        self.preservesLongPassthroughHold = preservesLongPassthroughHold
        self.adaptiveDelayFloor = adaptiveDelayFloor
        self.decoupledPlayoutBound = decoupledPlayoutBound
    }

    mutating func resetTiming(retainingReadinessAt now: Double? = nil, preservingClock: Bool = false) {
        if !preservingClock {
            clock = CaptureClock()
            arrivalSamples.removeAll(keepingCapacity: true)
        }
        recoveryCosts.removeAll()
        hasWorkInCurrentTiming = false
        overrunEndedAt = nil
        // Keep the overload hold and its probe schedule across reference resets.
        if preservesLongPassthroughHold, let now, passthroughActive {
            // Freeze passthrough delay decay across menu static holds even when 60 fps passthrough lasted
            // longer than 2 s without appending 2× readiness samples, preserving both `passthroughDelay`
            // and learned 2× readiness for instant return to interpolation.
            passthroughFramesSinceStart = 0
            if let last = samples.last?.time, now >= last, now - last > ContentCadence.maximumInterpolationGap {
                let relearningTime = Double(Self.minimumReadinessSamples + 2) * previousInterval
                resumeSampleWindow = (last - Self.readinessWindow, now + min(Self.readinessWindow, relearningTime))
                needsResumeSeed = true
            }
            return
        }
        guard let now, let last = samples.last?.time, now >= last, now - last <= Self.maximumReadinessHold else {
            clearReadiness()
            previousInterval = 0
            return
        }
        if passthroughActive {
            // Freeze passthrough delay decay across short static holds until active frames confirm again.
            passthroughFramesSinceStart = 0
        }
        if now - last > ContentCadence.maximumInterpolationGap {
            // Keep the last active window while fresh pairs replace it after a short static hold.
            let relearningTime = Double(Self.minimumReadinessSamples + 2) * previousInterval
            resumeSampleWindow = (last - Self.readinessWindow, now + min(Self.readinessWindow, relearningTime))
            needsResumeSeed = true
        }
    }

    private mutating func clearReadiness() {
        samples.removeAll(keepingCapacity: true)
        arrivalSamples.removeAll(keepingCapacity: true)
        computeSamples.removeAll(keepingCapacity: true)
        fullScaleComputeSamples.removeAll(keepingCapacity: true)
        fullScaleComputeFloor = 0
        decoupledBackoffFraction = 0
        decoupledBackoffHoldUntil = 0
        decoupledBackoffHoldSeconds = Self.decoupledBackoffBaseHold
        lastDecoupledBackoffUpdateAt = 0
        resumeSampleWindow = nil
        needsResumeSeed = false
        passthroughActive = false
        passthroughDelay = nil
        passthroughFramesSinceStart = 0
        selectedDelay = 0
        fullScaleSamples.removeAll(keepingCapacity: true)
        fullScaleRequiredFloor = 0
        shrinkNotBefore = 0
        shrinkCooldownSeconds = 0.25
        lastShrinkAt = nil
        lastReexpansionAt = nil
        recurringReexpansions = 0
        settlingAfterBootstrap = false
        overrunEndedAt = nil
        hasWorkInCurrentTiming = false
    }

    mutating func rebaseCaptureClock(ptsShift deltaPTS: Double) {
        clock.rebase(ptsShift: deltaPTS)
    }

    mutating func anchor(pts: Double, arrival: Double, interval: Double) -> Double {
        clock.anchor(pts: pts, arrival: arrival, interval: interval)
    }

    /// Schedules a native 1× frame inside a 2× session (e.g., 60 fps menu inside 30→60) on the shared
    /// `anchor + delay` timeline without decaying learned 2× readiness samples or interval history.
    /// When `decayPassthroughDelay` is enabled, sustained passthrough gradually lowers the active passthrough
    /// delay toward `max(coldDelay, minimumDelayFloor)` while keeping `selectedDelay` intact for returning to 2×
    /// and freezing decay across menu static-hold endpoints.
    mutating func passthroughFrame(
        sequence: Int64, pts: Double, anchor: Double, outputInterval: Double,
        bufferedFrames: Double, now: Double, activatePassthrough: Bool = true,
        compactColdDelay: Bool = ContentCadence.interactiveSixtyGuardEnabled,
        decayPassthroughDelay: Bool = LivePresentationController.passthroughDelayDecayEnabled,
        minimumDelayFloor: Double = 0
    ) -> LiveFrameTiming {
        let interval = max(0.001, outputInterval)
        let extra = max(0, bufferedFrames - 1) * interval
        let coldDelay = compactColdDelay ? (interval + extra) : (interval * 2 + extra)
        let floor = minimumDelayFloor.isFinite && minimumDelayFloor > 0 ? minimumDelayFloor : 0
        let decayFloor = max(coldDelay, floor)
        let delay: Double
        if activatePassthrough {
            if !passthroughActive {
                passthroughActive = true
                passthroughFramesSinceStart = 0
                passthroughDelay = max(decayFloor, selectedDelay > 0 ? selectedDelay : coldDelay)
            }
            passthroughFramesSinceStart += 1
            var activeDelay = max(decayFloor, passthroughDelay ?? (selectedDelay > 0 ? selectedDelay : coldDelay))
            if decayPassthroughDelay,
                passthroughFramesSinceStart > Self.passthroughDecayConfirmationFrames,
                activeDelay > decayFloor
            {
                let step = min(0.0005, interval / 32)
                activeDelay = max(decayFloor, activeDelay - step)
                passthroughDelay = activeDelay
            }
            delay = activeDelay
        } else if passthroughActive {
            // Keep the active passthrough delay steady across static-hold pause/scroll transitions
            // instead of jumping back to the 2× delay and triggering audio resyncs.
            passthroughFramesSinceStart = 0
            delay = max(decayFloor, passthroughDelay ?? (selectedDelay > 0 ? selectedDelay : coldDelay))
        } else {
            delay = max(floor, selectedDelay > 0 ? selectedDelay : coldDelay)
        }
        let pair = LivePairTiming(
            sequence: sequence, sourcePTS: pts, anchor: anchor, interval: interval,
            multiplier: 1, probe: false, evaluate: false, bootstrap: false, delay: delay)
        return LiveFrameTiming(
            pair: pair, deadline: anchor + delay, requiredDelay: max(0, now - anchor),
            queuePolicy: .ordered)
    }

    mutating func beginPair(
        sequence: Int64, pts: Double, anchor: Double, interval: Double,
        multiplier: Int, bufferedFrames: Double, now: Double, learnsCaptureBursts: Bool = false,
        targetPresentationMissCount: Int = 0, lastTargetPresentationMissAt: Double = 0
    ) -> LivePairTiming {
        if previousInterval > 0, abs(interval - previousInterval) > max(0.002, previousInterval * 0.3) {
            clearReadiness()
            recoveryCosts.removeAll()
            if held {
                nextProbe = now
                probeBackoff = 1
            }
        }
        previousInterval = interval
        if passthroughActive {
            passthroughActive = false
            passthroughDelay = nil
            passthroughFramesSinceStart = 0
            if let last = samples.last?.time, samples.count >= Self.minimumReadinessSamples,
                now >= last, selectedDelay > 0
            {
                // Preserve learned 2× readiness across arbitrarily long 60 fps passthrough spans
                // so returning to 30 fps does not re-enter bootstrap or drop the first midpoint.
                let relearningTime = Double(Self.minimumReadinessSamples + 2) * interval
                resumeSampleWindow = (last - Self.readinessWindow, now + min(Self.readinessWindow, relearningTime))
            }
        }
        if let resumeSampleWindow, now >= resumeSampleWindow.expires { self.resumeSampleWindow = nil }
        let oldest = min(now - Self.readinessWindow, resumeSampleWindow?.oldest ?? now)
        samples.removeAll { $0.time < oldest || now < $0.time }
        if decoupledPlayoutBound {
            let arrivalOldest = min(
                now - Self.decoupledArrivalWindow,
                resumeSampleWindow.map { $0.oldest - (Self.decoupledArrivalWindow - Self.readinessWindow) } ?? now)
            arrivalSamples.removeAll { $0.time < arrivalOldest || now < $0.time }
            let computeOldest = min(
                now - Self.decoupledComputeWindow,
                resumeSampleWindow.map { $0.oldest - (Self.decoupledComputeWindow - Self.readinessWindow) } ?? now)
            computeSamples.removeAll { $0.time < computeOldest || now < $0.time }
        }
        let outputInterval = interval / Double(multiplier)
        let extra = max(0, bufferedFrames - 1) * outputInterval
        let bootstrap = samples.count < Self.minimumReadinessSamples
        if decoupledPlayoutBound, learnsCaptureBursts {
            updateDecoupledPresentationBackoff(
                missCount: targetPresentationMissCount, lastMissAt: lastTargetPresentationMissAt,
                now: now, bootstrap: bootstrap)
        }
        let required = samples.map(\.required).sorted()
        var p95 =
            required.isEmpty
            ? interval : required[min(required.count - 1, Int(ceil(Double(required.count) * 0.95)) - 1)]
        let healthyTail = samples.suffix(Self.minimumReadinessSamples)
        let recoveringFromOverrun: Bool
        if multiplier == 2, bufferedFrames == 1, let overrunEndedAt,
            now - overrunEndedAt <= 2.0, !bootstrap, let first = healthyTail.first, first.time > overrunEndedAt,
            let recentRequired = healthyTail.lazy.map(\.required).max()
        {
            // After a full run of on-budget pairs, stop carrying the old burst in the delay target.
            p95 = min(p95, recentRequired)
            recoveringFromOverrun = true
        } else {
            recoveringFromOverrun = false
        }
        // Leave up to one high-refresh scanout of headroom when UVC delivery wanders.
        let readinessMargin = learnsCaptureBursts ? min(outputInterval / 2, max(0.001, 2 * clock.jitter)) : 0.001
        let baselineTarget = p95 + readinessMargin
        let targetBase: Double
        if decoupledPlayoutBound, learnsCaptureBursts,
            arrivalSamples.count >= Self.minimumReadinessSamples,
            computeSamples.count >= Self.minimumReadinessSamples
        {
            let sortedArrival = arrivalSamples.map(\.required).sorted()
            let arrivalHigh = max(
                0,
                sortedArrival[min(sortedArrival.count - 1, Int(ceil(Double(sortedArrival.count) * 0.98)) - 1)])
            let sortedCompute = computeSamples.map(\.required).sorted()
            let computeHigh =
                sortedCompute[min(sortedCompute.count - 1, Int(ceil(Double(sortedCompute.count) * 0.98)) - 1)]
            let decoupledTarget = max(
                p95 + Self.decoupledSafetyMargin,
                arrivalHigh + computeHigh + Self.decoupledSafetyMargin)
            let decoupledBase = min(baselineTarget, decoupledTarget)
            targetBase = decoupledBase + (baselineTarget - decoupledBase) * decoupledBackoffFraction
        } else {
            targetBase = baselineTarget
        }
        // At most two source intervals: sustained overload must bypass FG, never buy unlimited delay.
        let target = min(interval * 2, max(outputInterval, targetBase + extra))
        if bootstrap {
            selectedDelay = interval + extra
            shrinkNotBefore = now + 0.25
            shrinkCooldownSeconds = 0.25
            lastShrinkAt = nil
            lastReexpansionAt = nil
            recurringReexpansions = 0
            settlingAfterBootstrap = true
        } else if target >= selectedDelay {
            let recentOverrun = overrunEndedAt.map { now - $0 <= 2.0 } ?? false
            if adaptiveShrinkCooldown, !recentOverrun, target > selectedDelay + 0.001,
                let lastShrinkAt, now >= lastShrinkAt, now - lastShrinkAt <= 4.0
            {
                if let lastReexpansionAt, now - lastReexpansionAt <= 6.0 {
                    recurringReexpansions += 1
                } else {
                    recurringReexpansions = 1
                }
                lastReexpansionAt = now
                if recurringReexpansions >= 2 {
                    shrinkCooldownSeconds = min(4.0, max(2.5, shrinkCooldownSeconds * 2))
                }
                shrinkNotBefore = now + shrinkCooldownSeconds
            } else if target > selectedDelay + 0.0001 {
                shrinkNotBefore = now + (recentOverrun ? 0.25 : shrinkCooldownSeconds)
            } else if adaptiveShrinkCooldown, !recentOverrun, shrinkCooldownSeconds > 0.25 {
                // Current elevated delay was actively needed again; renew cooldown so recurring waves stay smooth.
                shrinkNotBefore = max(shrinkNotBefore, now + shrinkCooldownSeconds)
            }
            selectedDelay = target
            settlingAfterBootstrap = false
        } else {
            selectedDelay = min(interval * 2, selectedDelay)
            let excess = selectedDelay - target
            if excess <= 0.004 { settlingAfterBootstrap = false }
            if adaptiveShrinkCooldown, !recoveringFromOverrun, shrinkCooldownSeconds > 0.25, excess <= 0.0005 {
                shrinkNotBefore = max(shrinkNotBefore, now + shrinkCooldownSeconds)
            }
            if recoveringFromOverrun || now >= shrinkNotBefore {
                let step = recoveringFromOverrun ? 0.001 : (settlingAfterBootstrap ? min(0.001, excess / 4) : 0.00025)
                let nextDelay = max(target, selectedDelay - min(step, outputInterval / 8))
                if !settlingAfterBootstrap && !recoveringFromOverrun && nextDelay < selectedDelay - 1e-9 {
                    lastShrinkAt = now
                }
                selectedDelay = nextDelay
                if let lastReexpansionAt, now - lastReexpansionAt > 8.0 {
                    shrinkCooldownSeconds = 0.25
                    recurringReexpansions = 0
                    self.lastReexpansionAt = nil
                }
            }
        }
        let probe = held && now >= nextProbe
        if probe { probes += 1 }
        if held && !probe { bypassedPairs += 1 }
        let resumesAfterHold = needsResumeSeed
        needsResumeSeed = false
        return LivePairTiming(
            sequence: sequence, sourcePTS: pts, anchor: anchor, interval: interval,
            multiplier: multiplier, probe: probe, evaluate: !held || probe, bootstrap: bootstrap,
            delay: selectedDelay, resumesAfterHold: resumesAfterHold, learnsCaptureBursts: learnsCaptureBursts)
    }

    private mutating func updateDecoupledPresentationBackoff(
        missCount: Int, lastMissAt: Double, now: Double, bootstrap: Bool
    ) {
        if lastDecoupledBackoffUpdateAt > 0, now > lastDecoupledBackoffUpdateAt, decoupledBackoffFraction > 0 {
            if now >= decoupledBackoffHoldUntil {
                let decayStart = max(lastDecoupledBackoffUpdateAt, decoupledBackoffHoldUntil)
                let elapsed = max(0, now - decayStart)
                decoupledBackoffFraction = max(
                    0, decoupledBackoffFraction - elapsed / Self.decoupledBackoffRecoveryWindow)
                if decoupledBackoffFraction == 0,
                    now >= decoupledBackoffHoldUntil + Self.decoupledBackoffRecoveryWindow
                {
                    decoupledBackoffHoldSeconds = Self.decoupledBackoffBaseHold
                }
            }
        }
        lastDecoupledBackoffUpdateAt = now
        guard missCount > observedPresentationMissCount else { return }
        observedPresentationMissCount = missCount
        guard !bootstrap, lastMissAt.isFinite, lastMissAt > 0,
            now - lastMissAt <= 1.0, lastMissAt - now <= 0.05
        else { return }
        if decoupledBackoffFraction > 0
            || (decoupledBackoffHoldUntil > 0 && now <= decoupledBackoffHoldUntil + 2.0)
        {
            decoupledBackoffHoldSeconds = min(Self.decoupledBackoffMaxHold, decoupledBackoffHoldSeconds * 2)
        } else {
            decoupledBackoffHoldSeconds = Self.decoupledBackoffBaseHold
        }
        decoupledBackoffFraction = 1.0
        decoupledBackoffHoldUntil = now + decoupledBackoffHoldSeconds
    }

    mutating func complete(
        _ pair: LivePairTiming, requiredDelay: Double, execution: Double, now: Double,
        transportIntervalWhenDropping: Double? = nil, inputArrival: Double? = nil,
        contentHitch: Bool = false, reducedLatencyScale: Bool = false
    ) {
        guard pair.evaluate, execution.isFinite, execution >= 0 else { return }
        let previous = work.last
        if !held, pair.multiplier == 2, inputArrival != nil, execution > pair.interval {
            overrunEndedAt = now
        }
        // Learn recurring short UVC bursts in the affected mode. Long holds would consume
        // the delay budget and should never set the readiness of subsequent pairs.
        let shortCaptureBurst = pair.learnsCaptureBursts && requiredDelay <= 2 * pair.interval
        let recordReadiness =
            !contentHitch || shortCaptureBurst || pair.bootstrap || samples.count < Self.minimumReadinessSamples
        if !held, recordReadiness, requiredDelay.isFinite, requiredDelay > 0, requiredDelay < 2 {
            let queueDelay: Double
            if hasWorkInCurrentTiming, !pair.bootstrap, !pair.resumesAfterHold, pair.multiplier == 2,
                let inputArrival, inputArrival.isFinite,
                let previous, previous.cost > previous.budget, !previous.severe,
                execution <= pair.interval * 0.9, transportIntervalWhenDropping == nil,
                previous.finished > inputArrival, previous.finished <= now,
                previous.finished - inputArrival <= pair.interval
            {
                // Learn from the healthy pair without counting the preceding overrun twice.
                queueDelay = previous.finished - inputArrival
            } else {
                queueDelay = 0
            }
            let effectiveRequired = max(0, requiredDelay - queueDelay)
            if !reducedLatencyScale {
                fullScaleSamples.append(effectiveRequired)
                if fullScaleSamples.count > 16 { fullScaleSamples.removeFirst(fullScaleSamples.count - 16) }
                if fullScaleSamples.count >= Self.minimumReadinessSamples {
                    let sortedFull = fullScaleSamples.sorted()
                    // Use p75 of genuine full-scale pairs only (decoupled from synthetic reduced-scale
                    // floor samples) so one-off ANE spikes never ratchet `selectedDelay` upward.
                    fullScaleRequiredFloor =
                        sortedFull[
                            min(sortedFull.count - 1, Int(ceil(Double(sortedFull.count) * 0.75)) - 1)]
                }
            }
            let recordedRequired: Double
            if adaptiveDelayFloor, reducedLatencyScale, fullScaleRequiredFloor > 0 {
                recordedRequired = max(effectiveRequired, fullScaleRequiredFloor)
            } else {
                recordedRequired = effectiveRequired
            }
            samples.append(Sample(time: now, required: recordedRequired))
            if samples.count > 64 { samples.removeFirst(samples.count - 64) }
            if decoupledPlayoutBound, let inputArrival, inputArrival.isFinite, pair.anchor.isFinite {
                let arrivalOffset = inputArrival - pair.anchor
                let computeWithPhase = effectiveRequired - arrivalOffset
                if abs(arrivalOffset) < 0.25, computeWithPhase > 0, computeWithPhase < 2 {
                    arrivalSamples.append(Sample(time: now, required: arrivalOffset))
                    if arrivalSamples.count > 192 { arrivalSamples.removeFirst(arrivalSamples.count - 192) }
                    if !reducedLatencyScale {
                        fullScaleComputeSamples.append(computeWithPhase)
                        if fullScaleComputeSamples.count > 16 {
                            fullScaleComputeSamples.removeFirst(fullScaleComputeSamples.count - 16)
                        }
                        if fullScaleComputeSamples.count >= Self.minimumReadinessSamples {
                            let sortedComputeFull = fullScaleComputeSamples.sorted()
                            fullScaleComputeFloor =
                                sortedComputeFull[
                                    min(
                                        sortedComputeFull.count - 1,
                                        Int(ceil(Double(sortedComputeFull.count) * 0.75)) - 1)]
                        }
                    }
                    let recordedCompute: Double
                    if adaptiveDelayFloor, reducedLatencyScale, fullScaleComputeFloor > 0 {
                        recordedCompute = max(computeWithPhase, fullScaleComputeFloor)
                    } else {
                        recordedCompute = computeWithPhase
                    }
                    computeSamples.append(Sample(time: now, required: recordedCompute))
                    if computeSamples.count > 320 { computeSamples.removeFirst(computeSamples.count - 320) }
                }
            }
            if pair.bootstrap { selectedDelay = pair.delay }
        }
        // Keep a bounded native probe window. One moderate scheduling spike must not
        // throw away all progress, while sustained or severe overload still backs off.
        if pair.probe {
            let ratio = execution / pair.interval
            recoveryCosts.append(ratio)
            if recoveryCosts.count > 8 { recoveryCosts.removeFirst() }
            let good = recoveryCosts.filter { $0 <= 0.9 }.count
            let mean = recoveryCosts.reduce(0, +) / Double(recoveryCosts.count)
            if recoveryCosts.count == 8, good >= 7, mean <= 0.9,
                recoveryCosts.suffix(2).allSatisfy({ $0 <= 0.9 })
            {
                held = false
                transitions += 1
                clearReadiness()
                work.removeAll(keepingCapacity: true)
                probeBackoff = 1
                recoveryCosts.removeAll()
            } else if ratio <= 1.25
                && (recoveryCosts.count < 3 || recoveryCosts.suffix(3).contains(where: { $0 <= 0.9 }))
            {
                nextProbe = now
            } else {
                recoveryCosts.removeAll()
                nextProbe = now + probeBackoff
                probeBackoff = min(4, probeBackoff * 2)
            }
        } else {
            let windowStart = now - 1.25
            work.removeAll { $0.finished < windowStart || now < $0.finished }
            // Backpressure can widen the gap between accepted frames. Allow two transport ticks
            // for content carried as duplicate pairs when estimating the budget under input loss.
            let severeBudget = min(pair.interval, transportIntervalWhenDropping.map { $0 * 2 } ?? pair.interval)
            let severe = execution >= Self.minimumSevereExecution && execution >= severeBudget * 2
            work.append(WorkSample(finished: now, cost: execution, budget: pair.interval, severe: severe))
            hasWorkInCurrentTiming = true
            if work.count > 128 { work.removeFirst(work.count - 128) }
            var surplus = 0.0
            var slowPairs = 0
            var severePairs = 0
            var severeWork = 0.0
            for sample in work {
                surplus += sample.cost - sample.budget * 1.05
                if sample.cost > sample.budget { slowPairs += 1 }
                if sample.severe {
                    severePairs += 1
                    severeWork += min(sample.cost, sample.finished - windowStart)
                } else {
                    severeWork -= max(0, sample.budget - sample.cost)
                }
            }
            // Slow completions can leave too few samples for the ordinary overload rule.
            let repeatedSevere = severePairs >= 2 && severeWork >= 0.5
            // One operation can span the entire window. Keep evidence of the immediately
            // preceding severe operation when the processor stayed busy across the boundary.
            let continuousSevere =
                severe && execution >= 1
                && (previous.map { $0.severe && $0.finished <= now && now - $0.finished <= execution + 0.25 } ?? false)
            let sustainedOverload = now - (work.first?.finished ?? now) >= 1 && slowPairs >= 8 && surplus > 0
            if repeatedSevere || continuousSevere || sustainedOverload {
                held = true
                transitions += 1
                work.removeAll(keepingCapacity: true)
                recoveryCosts.removeAll()
                nextProbe = now + 1
            }
        }
    }
}
