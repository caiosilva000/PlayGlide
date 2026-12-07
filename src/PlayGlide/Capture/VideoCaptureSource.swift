import CoreMedia
import Foundation

protocol VideoCaptureSource: Actor {
    func start() async throws -> AsyncThrowingStream<VideoFrame, Error>
    func stop() async
}

struct CaptureFormatDescriptor: Identifiable, Sendable, Equatable {
    let id: String
    let index: Int
    let size: VideoSize
    let subtype: UInt32
    let duration: CMTime
    var fps: Double { 1 / duration.seconds }
    static func isCompressed(subtype: UInt32) -> Bool {
        switch fourCC(subtype) {
        case "dmb1", "MJPG", "mjpg", "jpeg", "mjpa", "mjpb", "avc1", "avc3", "hvc1", "hev1": true
        default: false
        }
    }
    var isCompressed: Bool { Self.isCompressed(subtype: subtype) }
    var title: AppText {
        let format = "\(size) · \(fps.formatted(.number.precision(.fractionLength(0...2)))) fps · \(fourCC(subtype))"
        guard isCompressed else { return AppText(verbatim: format) }
        return AppText("\(format)（压缩）", "\(format) (Compressed)")
    }

    fileprivate static func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.isCompressed != rhs.isCompressed { return !lhs.isCompressed }
        if lhs.size.pixels != rhs.size.pixels { return lhs.size.pixels > rhs.size.pixels }
        let durationOrder = CMTimeCompare(lhs.duration, rhs.duration)
        if durationOrder != 0 { return durationOrder < 0 }
        if lhs.size != rhs.size { return lhs.size.width > rhs.size.width }
        let lhsIsVideoRangeNV12 = lhs.subtype == 0x3432_3076  // 420v
        let rhsIsVideoRangeNV12 = rhs.subtype == 0x3432_3076
        if lhsIsVideoRangeNV12 != rhsIsVideoRangeNV12 { return lhsIsVideoRangeNV12 }
        return lhs.index < rhs.index
    }
}

struct CaptureDeviceDescriptor: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let formats: [CaptureFormatDescriptor]
    let hasBuiltInAudio: Bool

    init(id: String, name: String, formats: [CaptureFormatDescriptor], hasBuiltInAudio: Bool = false) {
        self.id = id
        self.name = name
        self.hasBuiltInAudio = hasBuiltInAudio
        var unique: [CaptureFormatDescriptor] = []
        for candidate in formats.sorted(by: CaptureFormatDescriptor.precedes) {
            if !unique.contains(where: {
                $0.size == candidate.size && $0.subtype == candidate.subtype
                    && abs($0.duration.seconds - candidate.duration.seconds) < 0.000002
            }) {
                unique.append(candidate)
            }
        }
        self.formats = unique
    }

    /// Prefer 59.94 or 60 Hz capture formats, starting with uncompressed 1080p.
    /// A compressed 1080p mode gives way only to an uncompressed mode at the same rate and at least its size;
    /// USB 2.0 cards often offer raw modes only at low rates or small sizes.
    var preferredFormat: CaptureFormatDescriptor? {
        let hd = InputPreset.hd1080.size
        let fullRate = formats.filter { abs($0.fps - 60) < 0.1 }
        if let raw = fullRate.first(where: { $0.size == hd && !$0.isCompressed }) { return raw }
        if let raw = fullRate.first(where: { $0.size.pixels >= hd.pixels && !$0.isCompressed }) { return raw }
        if let compressed = fullRate.first(where: { $0.size == hd }) { return compressed }
        // `max(by:)` keeps the first of equal sizes, and the sorted list puts raw modes first.
        return fullRate.max { $0.size.pixels < $1.size.pixels } ?? formats.first
    }
}

struct CaptureAudioDeviceDescriptor: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let isExternal: Bool
    let manufacturer: String

    init(id: String, name: String, isExternal: Bool = true, manufacturer: String = "") {
        self.id = id
        self.name = name
        self.isExternal = isExternal
        self.manufacturer = manufacturer
    }

    private static let genericTokens: Set<String> = [
        "usb", "audio", "video", "capture", "hdmi", "device", "input", "digital", "interface", "game", "card", "hd",
    ]
    private static let builtInExcludedSubstrings: [String] = [
        "macbook", "built-in", "内建", "microphone", "麦克风", "airpods", "iphone", "ipad", "continuity", "teams",
        "zoom", "blackhole", "loopback",
    ]

    /// Finds an external HDMI audio companion matching `videoDevice` without ever auto-selecting a built-in mic.
    static func recommendedMatch(
        for videoDevice: CaptureDeviceDescriptor, in audioDevices: [CaptureAudioDeviceDescriptor]
    ) -> CaptureAudioDeviceDescriptor? {
        let videoNorm = normalizedName(videoDevice.name)
        guard !videoNorm.isEmpty else { return nil }
        let videoTokens = distinctiveTokens(from: videoDevice.name)
        let videoAllTokens = allTokens(from: videoDevice.name)

        let candidates = audioDevices.filter { candidate in
            guard candidate.isExternal else { return false }
            let lower = candidate.name.lowercased()
            if builtInExcludedSubstrings.contains(where: { lower.contains($0) }) { return false }
            return true
        }
        guard !candidates.isEmpty else { return nil }

        // 1. Exact normalized name match (most UVC+UAC cards like Elgato 4K X share the exact localized name).
        if let exact = candidates.first(where: { normalizedName($0.name) == videoNorm }) {
            return exact
        }
        // 2. Substring containment on normalized names (e.g. "Game Capture 4K X" vs "Elgato Game Capture 4K X").
        if let contained = candidates.first(where: {
            let norm = normalizedName($0.name)
            return !norm.isEmpty && (norm.contains(videoNorm) || videoNorm.contains(norm))
        }) {
            return contained
        }
        // 3. Distinctive model-token overlap (e.g. "4k", "elgato", "gc553", "camlink").
        var best: (device: CaptureAudioDeviceDescriptor, score: Int)?
        for candidate in candidates {
            let audioTokens = distinctiveTokens(from: candidate.name)
            let sharedDistinctive = videoTokens.intersection(audioTokens).count
            guard sharedDistinctive > 0 else { continue }
            let sharedAll = videoAllTokens.intersection(allTokens(from: candidate.name)).count
            let manufacturerBonus =
                !candidate.manufacturer.isEmpty
                    && videoNorm.contains(normalizedName(candidate.manufacturer)) ? 2 : 0
            let score = sharedDistinctive * 10 + sharedAll + manufacturerBonus
            if best == nil || score > best!.score {
                best = (candidate, score)
            }
        }
        return best?.device
    }

    static func normalizedName(_ name: String) -> String {
        allTokens(from: name).sorted().joined(separator: " ")
    }

    private static func allTokens(from name: String) -> Set<String> {
        let parts = name.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
        return Set(parts.filter { !$0.isEmpty })
    }

    private static func distinctiveTokens(from name: String) -> Set<String> {
        allTokens(from: name).filter { token in
            !genericTokens.contains(token) && (token.count >= 2 || token.first?.isNumber == true)
        }
    }
}

struct AudioOutputDeviceDescriptor: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let isDefault: Bool
}

/// Physical CoreAudio output device identity used to detect default-route swaps (`nil -> nil`)
/// and same-device sample-rate or I/O buffer changes without polling inside real-time locks.
struct AudioOutputDeviceIdentity: Sendable, Equatable {
    let deviceID: UInt32
    let uniqueID: String
    let nominalSampleRate: Double
    let bufferFrameSize: UInt32
    let outputLatencySeconds: Double
}

struct AudioOutputRouteResolution: Sendable, Equatable {
    /// Target UID for `AVSampleBufferAudioRenderer.audioOutputDeviceUniqueID` (`nil` follows system default).
    let targetUID: String?
    /// Actual physical CoreAudio device currently backing `targetUID`, when available.
    let physical: AudioOutputDeviceIdentity?
}

extension Notification.Name {
    static let playGlideAudioOutputDevicesDidChange = Notification.Name("com.playglide.audioOutputDevicesDidChange")
}

enum AudioOutputRouteResolver {
    /// Resolves a requested CoreAudio output device UID against currently available output devices.
    /// Returns `nil` to follow the macOS system default when empty or disconnected.
    static func resolvedDeviceUID(
        requested: String, available: [AudioOutputDeviceDescriptor]
    ) -> String? {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return available.contains(where: { $0.id == trimmed }) ? trimmed : nil
    }
}

/// Pure classifier for incoming capture frames so HDMI hot re-handshakes and transient HDR frames
/// never terminate the session and remain unit-testable without hardware.
struct CaptureSampleGate: Sendable {
    static let maxWidth = 3840
    static let maxHeight = 2160
    static let hdrWarning = AppText(
        "当前色彩模式为 SDR。请将输入切换为 SDR，或为 HDR10 信号选择自动 / HDR10 PQ。",
        "The color mode is SDR. Switch the source to SDR, or select Automatic / HDR10 PQ for HDR10 input.")
    static let sdrInHDRWarning = AppText(
        "当前色彩模式固定为 HDR10 PQ，但输入信号为 SDR（Rec.709），画面可能偏暗。建议切换为自动识别。",
        "Color mode is fixed to HDR10 PQ, but the input is SDR (Rec.709) and may look dim. Switch to Automatic.")

    enum Decision: Sendable, Equatable {
        case accept(rehandshaked: Bool, warning: AppText? = nil)
        case dropTransient(hdr: Bool, warning: AppText?)
    }

    private(set) var lastObservedSize: VideoSize?

    /// Standard 8-bit UVC capture formats (`420v`, `420f`, `2vuy`, `yuvs`) hardcode Rec.709 / SMPTE 240M
    /// transfer metadata on macOS even when carrying raw HDR10 PQ passthrough (e.g. Elgato 4K X `420v`).
    /// Only 10-bit+ capture surfaces carry trustworthy SDR-vs-PQ transfer tags when the user explicitly
    /// locks `colorMode == .hdr10PQ`.
    static func carriesReliableHDRTransferMetadata(pixelFormat: UInt32) -> Bool {
        switch pixelFormat {
        case 0x3432_3076,  // 420v (8-bit NV12 video range)
            0x3432_3066,  // 420f (8-bit NV12 full range)
            0x3276_7579,  // 2vuy (8-bit 4:2:2 UYVY)
            0x7975_7673:  // yuvs (8-bit 4:2:2 YUY2)
            return false
        default:
            return true
        }
    }

    mutating func evaluate(
        hasImage: Bool, size: VideoSize?, transferFunction: String?, timestampValid: Bool,
        allowsHDR: Bool = false, requiresHDR: Bool = false, reliableHDRTransferMetadata: Bool = true
    ) -> Decision {
        guard hasImage, let size else {
            return .dropTransient(hdr: false, warning: nil)
        }
        guard size.width > 0, size.height > 0, size.width <= Self.maxWidth, size.height <= Self.maxHeight else {
            return .dropTransient(
                hdr: false,
                warning: AppText(
                    "输入尺寸超出 4K 上限（\(size)），等待信号恢复",
                    "Input size exceeds the 4K limit (\(size)). Waiting for a supported signal."))
        }
        let isPQOrHLG = transferFunction == "SMPTE_ST_2084_PQ" || transferFunction == "ITU_R_2100_HLG"
        if !allowsHDR, isPQOrHLG {
            return .dropTransient(hdr: true, warning: Self.hdrWarning)
        }
        guard timestampValid else {
            return .dropTransient(hdr: false, warning: nil)
        }
        let rehandshaked = lastObservedSize != nil && lastObservedSize != size
        lastObservedSize = size
        let mismatchWarning: AppText? =
            if requiresHDR, reliableHDRTransferMetadata, let transferFunction, !isPQOrHLG,
                transferFunction == "ITU_R_709_2" || transferFunction == "IEC_sRGB"
                    || transferFunction == "SMPTE_240M_1995"
            {
                Self.sdrInHDRWarning
            } else {
                nil
            }
        return .accept(rehandshaked: rehandshaked, warning: mismatchWarning)
    }
}

/// Bounded automatic recovery policy for transient AVCaptureSession runtime errors during HDMI handshakes.
struct CaptureSessionRecoveryPolicy: Sendable {
    static let maxAttempts = 4
    static let windowSeconds = 15.0
    static let backoffMilliseconds = [250, 500, 1000, 1750]

    private var attempts: [Double] = []

    mutating func nextDelayMilliseconds(at now: Double, deviceConnected: Bool) -> Int? {
        guard deviceConnected, now.isFinite else { return nil }
        attempts.removeAll { now - $0 > Self.windowSeconds || now < $0 }
        guard attempts.count < Self.maxAttempts else { return nil }
        attempts.append(now)
        return Self.backoffMilliseconds[min(attempts.count - 1, Self.backoffMilliseconds.count - 1)]
    }

    mutating func reset() {
        attempts.removeAll()
    }
}

/// Strictly single-shot startup policy that requests one format-preserving UVC stream re-handshake when a fresh
/// capture session produces only uniform black frames across its initial startup window (e.g. cold-boot UVC Bulk
/// streams stuck in FID-sync / data-error black state). Immediately disarms on the first non-black frame and never
/// loops on legitimate persistent black sources (console powered off, HDCP, or extended loading screens).
struct ColdStartBlackFramePolicy: Sendable {
    static let observationWindowSeconds = 1.5
    static let minimumBlackFrames = 20

    struct TriggerSummary: Sendable, Equatable {
        let blackFrameCount: Int
        let elapsedSeconds: Double
        let pixelRange: PictureSignature.PixelRangeSummary
    }

    enum State: Sendable, Equatable {
        case observing
        case disarmed
        case triggered
    }

    enum Decision: Sendable, Equatable {
        case observing
        case disarmed
        case triggerRecovery(TriggerSummary)
    }

    private(set) var state: State = .observing
    private(set) var firstBlackAt: Double?
    private(set) var blackFrameCount = 0

    mutating func observe(at timestamp: Double, signature: PictureSignature?, enabled: Bool) -> Decision {
        guard enabled else {
            if state == .observing { state = .disarmed }
            return .disarmed
        }
        guard state == .observing else { return .disarmed }
        guard timestamp.isFinite else { return .observing }
        guard let signature, let range = signature.pixelRangeSummary(), signature.isUniformBlack else {
            state = .disarmed
            return .disarmed
        }
        if let started = firstBlackAt, timestamp >= started {
            blackFrameCount += 1
        } else {
            firstBlackAt = timestamp
            blackFrameCount = 1
        }
        let elapsed = timestamp - (firstBlackAt ?? timestamp)
        if blackFrameCount >= Self.minimumBlackFrames && elapsed >= Self.observationWindowSeconds {
            state = .triggered
            return .triggerRecovery(
                TriggerSummary(blackFrameCount: blackFrameCount, elapsedSeconds: elapsed, pixelRange: range))
        }
        return .observing
    }
}

func fourCC(_ value: UInt32) -> String {
    String(bytes: [24, 16, 8, 0].map { UInt8((value >> $0) & 0xff) }, encoding: .ascii) ?? String(value)
}
