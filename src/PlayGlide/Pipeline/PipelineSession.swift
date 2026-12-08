import CoreMedia
import Dispatch
import Foundation
import Synchronization

actor PipelineSession {
    /// Run `PipelineSession` and `FrameProcessor` actors on dedicated `.userInteractive` serial queues
    /// to prevent QoS dips between capture callbacks and presentation (`PLAYGLIDE_PIPELINE_UI_QOS=0` opts out).
    static let userInteractiveQoSEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_PIPELINE_UI_QOS"] != "0"
    /// Reset deduplication and interpolation references whenever input color mode transitions between SDR
    /// and HDR10 PQ (`PLAYGLIDE_COLOR_MODE_RESET=0` restores legacy size/epoch-only input resets for A/B).
    static let colorModeResetEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_COLOR_MODE_RESET"] != "0"

    static func inputResetReason(
        previousSize: VideoSize?, size: VideoSize,
        previousEpoch: UInt64?, epoch: UInt64?,
        previousHDR10: Bool?, isHDR10: Bool,
        resetsOnColorModeChange: Bool = PipelineSession.colorModeResetEnabled
    ) -> HistoryResetReason? {
        if previousSize == nil { return .startup }
        if previousSize != size { return .inputSizeChanged }
        if previousEpoch != epoch { return .windowTimestampEpoch }
        if resetsOnColorModeChange, let previousHDR10, previousHDR10 != isHDR10 {
            return .colorModeChanged
        }
        return nil
    }

    static func interpolationReset(
        reconfigured: Bool, inputResetReason: HistoryResetReason?,
        cadenceReset: Bool, cadenceResetReason: HistoryResetReason?,
        retainsReadinessOnReset: Bool, timelineDiscontinuity: Bool, sceneCut: Bool,
        preserveContinuousClock: Bool = LivePresentationController.preserveContinuousClockEnabled
    ) -> InterpolationReset {
        if reconfigured || inputResetReason != nil || timelineDiscontinuity {
            return .timing
        }
        if cadenceReset {
            if retainsReadinessOnReset { return .reference }
            if preserveContinuousClock && cadenceResetReason == .cadenceChanged {
                return .continuousCadence
            }
            return .timing
        }
        return sceneCut ? .reference : .none
    }

    let generation: UUID
    private(set) var settings: SessionDraft
    let mailbox: FrameMailbox
    nonisolated let usesUserInteractiveQueue: Bool
    private let resetsOnColorModeChange: Bool
    private let allow120HzCapture: Bool
    private let executorQueue: DispatchSerialQueue
    private let source: any VideoCaptureSource
    private let processor: FrameProcessor
    private let windowSource: WindowCaptureSource?
    private let performanceHoldSettle: Double
    private var pendingSettings: SessionDraft?
    private var stopped = false
    /// Created by `run()` for interpolated sessions and stopped when it returns.
    private(set) var performanceHold: PerformanceHold?

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    func activeQoSClass() -> qos_class_t { qos_class_self() }

    private static func usesAdaptiveHarmonicRate(for settings: SessionDraft) -> Bool {
        ContentCadence.dynamicCadenceCapEnabled && settings.source != .window
            && settings.interpolation == .double
            && (settings.contentMode == .automatic || ContentCadence.interactiveSixtyGuardEnabled)
    }

    private static func makeCadence(
        for settings: SessionDraft, adaptiveHarmonicRate: Bool, highRefresh120Hz: Bool = false
    ) -> ContentCadence {
        ContentCadence(
            toleratingWindowJitter: settings.usesStableWindowCadence,
            preservingRepeatedTransport: settings.preservesRepeatedTransportCadence,
            toleratingContentHitches: settings.source != .window
                && (settings.contentMode == .automatic || adaptiveHarmonicRate || highRefresh120Hz),
            adaptiveHarmonicRate: adaptiveHarmonicRate,
            highRefresh120Hz: highRefresh120Hz && settings.source != .window)
    }

    init(
        settings: SessionDraft, format: CaptureFormatDescriptor?, generation: UUID, mailbox: FrameMailbox,
        windowSource: WindowCaptureSource? = nil, preferFlowTextureViews: Bool = true,
        performanceHoldSettle: Double = PerformanceHold.settleSeconds,
        useUserInteractiveQueue: Bool = PipelineSession.userInteractiveQoSEnabled,
        resetsOnColorModeChange: Bool = PipelineSession.colorModeResetEnabled,
        allow120HzCapture: Bool = CaptureCatalog.allow120HzCaptureEnabled,
        customSource: (any VideoCaptureSource)? = nil
    ) throws {
        guard settings.isAvailableInBuild else {
            throw PipelineError(AppText("当前版本不支持所选采集设置。", "The selected capture settings are unavailable."))
        }
        self.settings = settings
        self.performanceHoldSettle = performanceHoldSettle
        self.generation = generation
        self.mailbox = mailbox
        self.usesUserInteractiveQueue = useUserInteractiveQueue
        self.resetsOnColorModeChange = resetsOnColorModeChange
        self.allow120HzCapture = allow120HzCapture
        self.executorQueue = DispatchSerialQueue(
            label: "PlayGlide.pipeline.session",
            qos: useUserInteractiveQueue ? .userInteractive : .unspecified)
        self.windowSource = settings.source == .window ? windowSource : nil
        if let customSource {
            source = customSource
        } else {
            switch settings.source {
            case .testPattern:
                #if PLAYGLIDE_DEVELOPMENT
                    source = SyntheticVideoSource(
                        size: settings.inputPreset.size, signal: settings.testSignal,
                        mailbox: mailbox, generation: generation)
                #else
                    throw PipelineError(AppText("请连接并选择采集卡。", "Connect and select a capture card."))
                #endif
            case .window:
                guard let windowSource, settings.windowSelectionID == windowSource.id else {
                    throw PipelineError(
                        AppText("请先选择要采集的目标窗口", "Choose a window to start capture."))
                }
                source = windowSource
            case .captureCard:
                guard let format, !settings.deviceID.isEmpty else {
                    throw PipelineError(
                        AppText("请选择采集卡及真实输入格式", "Select a capture card and an available input format."))
                }
                source = AVFoundationCaptureSource(
                    deviceID: settings.deviceID, format: format,
                    mailbox: mailbox, generation: generation,
                    audioEnabled: settings.audioEnabled, audioDeviceID: settings.audioDeviceID,
                    colorMode: settings.colorMode)
            }
        }
        processor = FrameProcessor(
            settings: settings, generation: generation, mailbox: mailbox,
            preferFlowTextureViews: preferFlowTextureViews,
            useUserInteractiveQueue: useUserInteractiveQueue,
            allow120HzCapture: allow120HzCapture
        )
        mailbox.configureAudioSynchronization(
            generation, enabled: settings.source == .captureCard && settings.audioEnabled)
    }

    @discardableResult
    func reconfigure(to next: SessionDraft) -> Bool {
        guard !stopped, next.isAvailableInBuild else { return false }
        let baseline = pendingSettings ?? settings
        guard baseline == next || baseline.canHotReconfigure(to: next) else { return false }
        pendingSettings = next == settings ? nil : next
        return true
    }

    func run() async throws {
        let detector = ContentDetector()
        var activeSettings = settings
        var adaptiveHarmonicRate = Self.usesAdaptiveHarmonicRate(for: activeSettings)
        var cadence = Self.makeCadence(
            for: activeSettings, adaptiveHarmonicRate: adaptiveHarmonicRate, highRefresh120Hz: allow120HzCapture)
        var previousSize: VideoSize?
        var windowEpoch: UInt64?
        var previousHDR10: Bool?
        var duplicateWork = 0.0
        var lastContentArrival: Double?
        var preserveAudioAnchorOnNextStartupReset = false
        var hold = PerformanceHold.applies(to: activeSettings) ? PerformanceHold() : nil
        performanceHold = hold
        defer { performanceHold?.stop() }
        do {
            try await windowSource?.configure(
                size: activeSettings.windowPreset.size, sampling: activeSettings.windowSampling, mailbox: mailbox,
                generation: generation, resolution: activeSettings.windowResolution)
            let frames = try await source.start()
            try Task.checkCancellation()
            for try await frame in frames {
                try Task.checkCancellation()
                if stopped { break }
                if frame.arrivalTime > 0 {
                    mailbox.recordStreamQueueWait(
                        seconds: max(0, mediaHostTime() - frame.arrivalTime), generation: generation)
                }
                var reconfigured = false
                if let next = pendingSettings {
                    pendingSettings = nil
                    if activeSettings.canHotReconfigure(to: next) {
                        let previousSettings = activeSettings
                        activeSettings = next
                        settings = next
                        adaptiveHarmonicRate = Self.usesAdaptiveHarmonicRate(for: next)
                        let processingChanged =
                            previousSettings.contentMode != next.contentMode
                            || previousSettings.interpolation != next.interpolation
                            || previousSettings.backend != next.backend
                            || previousSettings.hybridQuality != next.hybridQuality
                            || (!FrameProcessor.spatialHotToggleEnabled
                                && (previousSettings.upscaling != next.upscaling
                                    || previousSettings.outputPreset != next.outputPreset))
                            || previousSettings.presentationMode != next.presentationMode
                        if processingChanged {
                            detector.reset()
                            cadence = Self.makeCadence(
                                for: next, adaptiveHarmonicRate: adaptiveHarmonicRate,
                                highRefresh120Hz: allow120HzCapture)
                            duplicateWork = 0
                            preserveAudioAnchorOnNextStartupReset = CaptureAudioMonitor.smoothSyncEnabled
                            mailbox.flush(
                                generation, fromSequence: frame.sequence,
                                preserveAudioAnchor: CaptureAudioMonitor.smoothSyncEnabled)
                        }
                        let wantsHold = PerformanceHold.applies(to: next)
                        if wantsHold && hold == nil {
                            hold = PerformanceHold()
                            performanceHold = hold
                        } else if !wantsHold, let existingHold = hold {
                            existingHold.stop()
                            hold = nil
                            performanceHold = nil
                        }
                        hold?.release()
                        await processor.reconfigure(to: next)
                        reconfigured = processingChanged
                    }
                }
                let size = frame.size
                let isHDR10 = frame.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
                let inputResetReason = Self.inputResetReason(
                    previousSize: previousSize, size: size,
                    previousEpoch: windowEpoch, epoch: frame.windowStamp?.epoch,
                    previousHDR10: previousHDR10, isHDR10: isHDR10,
                    resetsOnColorModeChange: resetsOnColorModeChange)
                if inputResetReason != nil {
                    detector.reset()
                    cadence.reset()
                    duplicateWork = 0
                }
                previousSize = size
                windowEpoch = frame.windowStamp?.epoch
                previousHDR10 = isHDR10
                let start = mediaHostTime()
                let duplicate = detector.isDuplicate(frame, confirmDuplicate: activeSettings.contentMode == .automatic)
                let sceneCut = detector.sceneCut
                let detection = mediaHostTime() - start
                let decision = cadence.accept(
                    time: frame.presentationTime, duration: frame.duration,
                    sequence: frame.sequence, duplicate: duplicate, sceneCut: sceneCut,
                    arrival: frame.arrivalTime)
                mailbox.recordDetection(
                    frame, generation: generation, duration: detection, confirmation: detector.confirmationSeconds,
                    duplicate: decision == .duplicate)
                switch decision {
                case .invalid:
                    throw PipelineError(
                        AppText("输入没有有效的递增视频时间戳", "Input video timestamps are missing or out of order."))
                case .duplicate:
                    mailbox.mutate(generation) { $0.duplicates += 1 }
                    mailbox.noteContent(frame, duplicate: true, generation: generation)
                    duplicateWork += detection
                    continue
                case .keep(let reset, let interval):
                    // A transport discontinuity can retain a picture that matched the old reference.
                    if duplicate { detector.rebase(to: frame) }
                    if reset || lastContentArrival.map({ frame.arrivalTime - $0 > 0.25 }) == true {
                        duplicateWork = 0
                    }
                    lastContentArrival = frame.arrivalTime
                    // 4× gracefully degrades to 1× passthrough inside `FrameProcessor` during sustained >30 fps
                    // menus and resumes 4× automatically when 30 fps content returns, without killing capture/audio.
                    mailbox.mutate(generation) {
                        $0.content += 1
                        $0.contentInterval = interval.seconds
                        if cadence.ingressAffectedCadence { $0.ingressCadenceDisruptions += 1 }
                        if cadence.contentHitch { $0.contentHitches += 1 }
                    }
                    let resetHistory = Self.interpolationReset(
                        reconfigured: reconfigured, inputResetReason: inputResetReason,
                        cadenceReset: reset, cadenceResetReason: cadence.resetReason,
                        retainsReadinessOnReset: cadence.retainsReadinessOnReset,
                        timelineDiscontinuity: cadence.timelineDiscontinuity, sceneCut: sceneCut)
                    if let reason = inputResetReason ?? cadence.resetReason ?? (sceneCut ? .sceneCut : nil) {
                        mailbox.recordHistoryReset(frame, reason: reason, generation: generation)
                        // A scene/cadence reset invalidates interpolation references, not already-ready earlier images.
                        if cadence.timelineDiscontinuity {
                            let preserveAnchor =
                                preserveAudioAnchorOnNextStartupReset
                                && inputResetReason == nil && cadence.resetReason == .startup
                            mailbox.flush(
                                generation, fromSequence: frame.sequence, incomingPTS: frame.presentationTime,
                                preserveAudioAnchor: preserveAnchor)
                        }
                    }
                    preserveAudioAnchorOnNextStartupReset = false
                    hold?.release()
                    let contentNoted = Mutex(false)
                    let noteContentOnce: @Sendable () -> Void = { [mailbox, generation] in
                        let shouldNote = contentNoted.withLock { noted -> Bool in
                            guard !noted else { return false }
                            noted = true
                            return true
                        }
                        if shouldNote {
                            mailbox.noteContent(frame, duplicate: false, generation: generation)
                        }
                    }
                    try await processor.process(
                        frame, resetHistory: resetHistory, contentDuration: interval,
                        schedulingInterval: cadence.schedulingInterval,
                        contentWork: duplicateWork + detection, contentHitch: cadence.contentHitch,
                        phaseSlipOffset: cadence.phaseSlipOffset,
                        expiredPhaseSlipOffset: cadence.expiredPhaseSlipOffset
                    ) {
                        [mailbox] output in
                        mailbox.enqueue(output, countGenerated: true)
                        noteContentOnce()
                    }
                    noteContentOnce()
                    let transportInterval = frame.duration.seconds
                    let contentInterval = interval.seconds
                    let schedulingInterval = cadence.schedulingInterval?.seconds
                    let holdInterval = schedulingInterval ?? contentInterval
                    let passthroughNativeRate = FrameProcessor.shouldPassthroughHighRefresh(
                        deltaSeconds: contentInterval, schedulingSeconds: schedulingInterval,
                        transportSeconds: transportInterval, multiplier: activeSettings.interpolation.rawValue,
                        inputSize: size, source: activeSettings.source, contentMode: activeSettings.contentMode,
                        hybridQuality: activeSettings.hybridQuality,
                        dynamicCadenceCap: ContentCadence.dynamicCadenceCapEnabled,
                        interactiveSixtyGuard: ContentCadence.interactiveSixtyGuardEnabled,
                        allow120HzCapture: allow120HzCapture)
                    if let hold, !passthroughNativeRate || cadence.prewarmingReturnToThirty,
                        mailbox.presentationSurfaceIsStable(
                            generation, for: performanceHoldSettle, now: mediaHostTime())
                    {
                        let targetInterval = cadence.prewarmingReturnToThirty ? contentInterval : holdInterval
                        hold.hold(for: PerformanceHold.limit(contentInterval: targetInterval))
                    }
                }
                let elapsed = mediaHostTime() - start + duplicateWork
                duplicateWork = 0
                mailbox.mutate(generation) { $0.processingLatency.record(seconds: elapsed) }
            }
            await source.stop()
            await processor.reset()
        } catch {
            await source.stop()
            await processor.reset()
            throw error
        }
    }
    func stop() async {
        stopped = true
        await source.stop()
    }
}
