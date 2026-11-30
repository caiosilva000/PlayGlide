import Dispatch
import Foundation
import Synchronization

/// Keeps one CPU core busy from the end of an interpolated content pair until the next content frame,
/// so the next pair starts while the SoC is still in a high performance state.
///
/// Holding the performance state can improve interpolation latency at the cost of higher power use.
/// Wait for presentation to settle before spinning, since early late submissions can increase
/// compositor latency for the rest of the session. Set `PLAYGLIDE_PERFORMANCE_HOLD=0` to disable the hold.
final class PerformanceHold: Sendable {
    /// The preview must present to an unchanged drawable this long before a hold starts.
    static let settleSeconds = 3.0
    static let isEnabledByEnvironment = ProcessInfo.processInfo.environment["PLAYGLIDE_PERFORMANCE_HOLD"] != "0"

    /// Interpolated capture-card and test-pattern sessions; window capture is untested.
    /// `PLAYGLIDE_PERFORMANCE_HOLD=0` always disables the hold; otherwise `settings.powerPreference` controls it.
    static func applies(
        to settings: SessionDraft, environmentEnabled: Bool = PerformanceHold.isEnabledByEnvironment
    ) -> Bool {
        environmentEnabled && settings.powerPreference.allowsPerformanceHold
            && settings.interpolation != .off && settings.source != .window
    }

    /// Covers one content gap, ending soon after input stalls.
    static func limit(contentInterval: Double) -> Double {
        guard contentInterval.isFinite, contentInterval > 0 else { return 0.02 }
        return min(0.05, max(0.02, contentInterval * 1.5))
    }

    /// Scales or suppresses idle busy-spin duration under elevated macOS thermal states to protect ANE/GPU clocks.
    static func effectiveHoldDuration(
        requested seconds: Double, thermalState: ProcessInfo.ThermalState
    ) -> Double {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        switch thermalState {
        case .nominal, .fair:
            return seconds
        case .serious:
            return min(seconds, 0.008)
        case .critical:
            return 0
        @unknown default:
            return seconds
        }
    }

    private final class ObserverToken: @unchecked Sendable {
        let token: any NSObjectProtocol
        init(_ token: any NSObjectProtocol) { self.token = token }
    }

    /// Host-time bit pattern of the hold's end; zero while idle.
    private let until = Atomic<UInt64>(0)
    private let stopped = Atomic<Bool>(false)
    private let running = Atomic<Bool>(true)
    private let spinning = Atomic<Bool>(false)
    private let parked = Atomic<Bool>(false)
    private let holds = Atomic<Int>(0)
    private let thermalStateRaw: Atomic<Int>
    private let thermalObserver = Mutex<ObserverToken?>(nil)
    private let wake = DispatchSemaphore(value: 0)
    let usesFastPathSpin: Bool

    init(
        usesFastPathSpin: Bool = FrameMailbox.fastPathEnabled,
        initialThermalState: ProcessInfo.ThermalState? = nil
    ) {
        self.usesFastPathSpin = usesFastPathSpin
        let startingThermal = initialThermalState ?? ProcessInfo.processInfo.thermalState
        self.thermalStateRaw = Atomic<Int>(startingThermal.rawValue)
        if initialThermalState == nil {
            let observer = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                self?.updateThermalState(ProcessInfo.processInfo.thermalState)
            }
            thermalObserver.withLock { $0 = ObserverToken(observer) }
        }
        let thread = Thread { [self] in run() }
        thread.name = "PlayGlide.performance.hold"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    deinit {
        removeThermalObserver()
    }

    var thermalState: ProcessInfo.ThermalState {
        ProcessInfo.ThermalState(rawValue: thermalStateRaw.load(ordering: .acquiring)) ?? .nominal
    }

    func updateThermalState(_ state: ProcessInfo.ThermalState) {
        thermalStateRaw.store(state.rawValue, ordering: .releasing)
        if state == .critical {
            release()
        }
    }

    private func removeThermalObserver() {
        let observer = thermalObserver.withLock { existing -> ObserverToken? in
            let current = existing
            existing = nil
            return current
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer.token)
        }
    }

    /// Spins until `release()`, `stop()` or the given time elapses.
    func hold(for seconds: Double) {
        guard !stopped.load(ordering: .acquiring), seconds > 0 else { return }
        let effective = Self.effectiveHoldDuration(requested: seconds, thermalState: thermalState)
        guard effective > 0 else {
            until.store(0, ordering: .releasing)
            return
        }
        until.store((mediaHostTime() + effective).bitPattern, ordering: .sequentiallyConsistent)
        holds.add(1, ordering: .relaxed)
        if parked.exchange(false, ordering: .sequentiallyConsistent) {
            wake.signal()
        }
    }

    func release() { until.store(0, ordering: .releasing) }

    /// Ends the thread without waiting; it exits within one spin iteration.
    func stop() {
        removeThermalObserver()
        stopped.store(true, ordering: .sequentiallyConsistent)
        until.store(0, ordering: .sequentiallyConsistent)
        if parked.exchange(false, ordering: .sequentiallyConsistent) {
            wake.signal()
        }
    }

    var isRunning: Bool { running.load(ordering: .acquiring) }
    var isSpinning: Bool { spinning.load(ordering: .acquiring) }
    var isParked: Bool { parked.load(ordering: .acquiring) }
    var holdCount: Int { holds.load(ordering: .relaxed) }

    private func run() {
        let fastPath = usesFastPathSpin
        while !stopped.load(ordering: .acquiring) {
            parked.store(true, ordering: .sequentiallyConsistent)
            if stopped.load(ordering: .sequentiallyConsistent) {
                _ = parked.exchange(false, ordering: .sequentiallyConsistent)
                break
            }
            let pendingEnd = Double(bitPattern: until.load(ordering: .sequentiallyConsistent))
            if pendingEnd <= 0 || mediaHostTime() >= pendingEnd {
                wake.wait()
            }
            parked.store(false, ordering: .sequentiallyConsistent)
            while !stopped.load(ordering: .relaxed) {
                if thermalState == .critical { break }
                let end = Double(bitPattern: until.load(ordering: .acquiring))
                guard end > 0, mediaHostTime() < end else { break }
                if !spinning.load(ordering: .relaxed) { spinning.store(true, ordering: .releasing) }
                if fastPath {
                    for _ in 0..<128 {
                        if stopped.load(ordering: .relaxed) || until.load(ordering: .relaxed) == 0 { break }
                    }
                }
            }
            spinning.store(false, ordering: .releasing)
        }
        parked.store(false, ordering: .releasing)
        running.store(false, ordering: .releasing)
    }
}

/// How long the preview has presented to one drawable size without an interruption.
struct PresentationSurfaceStability: Sendable {
    /// A longer gap between presentations means the surface was paused, hidden or rebuilt.
    static let interruption = 0.25
    private(set) var since: Double?
    private var size: VideoSize?
    private var last: Double?

    mutating func observe(at time: Double, drawable: VideoSize?) {
        if since == nil || size != drawable || last.map({ time - $0 > Self.interruption }) ?? true {
            since = time
            size = drawable
        }
        last = max(time, last ?? time)
    }

    /// A zero duration does not wait for any presentation.
    func isStable(for seconds: Double, now: Double) -> Bool {
        guard seconds > 0 else { return true }
        guard let since, let last, now - last <= Self.interruption else { return false }
        return now - since >= seconds
    }
}
