import Accelerate
import CoreImage
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import Metal
import MetalFX
import VideoToolbox

enum InterpolationReset: Sendable {
    case none, reference, continuousCadence, timing
}

/// Evaluates media-engine `rg16Float` motion fields in O(N) (< 0.02 ms, zero heap allocations) to detect
/// extreme camera whip-pans where 2D optical flow breaks down around foreground silhouettes.
struct FastPanGuard: Sendable {
    struct Metrics: Sendable, Equatable {
        let p50: Float
        let p75: Float
        let p80: Float
        let coherence: Float
        let sampleCount: Int
    }

    private static let binCount = 64
    private static let binWidth: Float = 0.002
    /// Minimum directional coherence among fast-moving blocks to separate genuine camera pans
    /// from incoherent dark-scene motion-estimation noise or local fast objects.
    static let minimumCoherence: Float = 0.50
    /// Minimum normalized block speed included in directional coherence estimation (~77 px @ 4K).
    static let coherenceMinPanRatio: Float = 0.020

    private(set) var isActive = false
    private var calmPairs = 0
    private(set) var lastMetrics = Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)

    mutating func reset() {
        isActive = false
        calmPairs = 0
        lastMetrics = Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)
    }

    static func measure(backwardMotion: CVReadOnlyPixelBuffer, referenceSize: VideoSize) -> Metrics {
        let maxDim = Float(max(1, max(referenceSize.width, referenceSize.height)))
        let invDim = 1.0 / maxDim
        return backwardMotion.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half else {
                return Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)
            }
            guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else {
                return Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)
            }
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let width = CVPixelBufferGetWidth(pixel)
            let height = CVPixelBufferGetHeight(pixel)
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixel)
            guard width >= 4, height >= 4, bytesPerRow >= width * 4,
                let base = CVPixelBufferGetBaseAddress(pixel)
            else {
                return Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)
            }
            let step = width >= 96 ? 2 : 1
            let xStart = width > 4 ? 1 : 0
            let xEnd = width > 4 ? width - 1 : width
            let yStart = height > 4 ? 1 : 0
            let yEnd = height > 4 ? height - 1 : height
            var count = 0
            var fastSumX: Float = 0
            var fastSumY: Float = 0
            var fastSumMag: Float = 0
            var bins = (
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
            )
            return withUnsafeMutableBytes(of: &bins) { rawBins in
                let hist = rawBins.bindMemory(to: Int.self)
                var y = yStart
                while y < yEnd {
                    let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: Float16.self)
                    var x = xStart
                    while x < xEnd {
                        let vx = Float(rowPtr[x * 2])
                        let vy = Float(rowPtr[x * 2 + 1])
                        if vx.isFinite && vy.isFinite {
                            let mag = hypot(vx, vy)
                            let normMag = mag * invDim
                            let rawBin = Int(normMag / Self.binWidth)
                            let bin = min(Self.binCount - 1, max(0, rawBin))
                            hist[bin] &+= 1
                            count &+= 1
                            if normMag >= Self.coherenceMinPanRatio {
                                fastSumX += vx
                                fastSumY += vy
                                fastSumMag += mag
                            }
                        }
                        x &+= step
                    }
                    y &+= step
                }
                guard count > 0 else { return Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0) }
                let r50 = (count * 50) / 100
                let r75 = (count * 75) / 100
                let r80 = (count * 80) / 100
                var acc = 0
                var p50: Float = 0
                var p75: Float = 0
                var p80: Float = 0
                var found50 = false
                var found75 = false
                for b in 0..<Self.binCount {
                    acc &+= hist[b]
                    let center = (Float(b) + 0.5) * Self.binWidth
                    if !found50 && acc > r50 {
                        p50 = center
                        found50 = true
                    }
                    if !found75 && acc > r75 {
                        p75 = center
                        found75 = true
                    }
                    if acc > r80 {
                        p80 = center
                        break
                    }
                }
                let coherence = fastSumMag > 1e-4 ? hypot(fastSumX, fastSumY) / fastSumMag : 0
                return Metrics(p50: p50, p75: p75, p80: p80, coherence: coherence, sampleCount: count)
            }
        }
    }

    mutating func evaluate(metrics: Metrics, enabled: Bool) -> Bool {
        lastMetrics = metrics
        guard enabled else {
            isActive = false
            calmPairs = 0
            return false
        }
        guard metrics.sampleCount >= 16 else {
            if isActive {
                calmPairs += 1
                if calmPairs >= FastPanGuardPolicy.exitHoldPairs {
                    isActive = false
                    calmPairs = 0
                }
            }
            return isActive
        }
        let coherentFastPan = metrics.coherence >= Self.minimumCoherence
        if isActive {
            if metrics.p80 <= FastPanGuardPolicy.exitPanRatio || !coherentFastPan {
                calmPairs += 1
                if calmPairs >= FastPanGuardPolicy.exitHoldPairs {
                    isActive = false
                    calmPairs = 0
                }
            } else {
                calmPairs = 0
            }
        } else if metrics.p80 >= FastPanGuardPolicy.enterPanRatio && coherentFastPan {
            isActive = true
            calmPairs = 0
        }
        return isActive
    }

    mutating func evaluate(
        motionField: HybridInterpolator.MotionFields?, referenceSize: VideoSize, enabled: Bool
    ) -> Bool {
        guard enabled else {
            isActive = false
            calmPairs = 0
            return false
        }
        guard let backward = motionField?.backward else {
            return evaluate(metrics: Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0), enabled: enabled)
        }
        let metrics = Self.measure(backwardMotion: backward, referenceSize: referenceSize)
        return evaluate(metrics: metrics, enabled: enabled)
    }
}

/// Seamless Flow-Scale controller (`1080p ↔ 720p` VT) for 4K `hd1080` interpolation: keeps 100% interpolated
/// 60 fps cadence while shifting VT into 720p during medium/fast camera pans so large displacements stay
/// inside Apple's low-latency receptive field (cutting VT latency from ~11.6 ms to ~3.6 ms and avoiding
/// skull melting / 120 px silhouette smears).
struct AdaptiveFlowScaleController: Sendable {
    static let enterPanRatio: Float = 0.032
    static let exitPanRatio: Float = 0.022
    static let minimumCoherence: Float = 0.45
    static let exitHoldPairs = 2

    private(set) var isFastScale = false
    private var calmPairs = 0

    mutating func reset() {
        isFastScale = false
        calmPairs = 0
    }

    @discardableResult
    mutating func evaluate(metrics: FastPanGuard.Metrics, enabled: Bool) -> Bool {
        guard enabled else {
            isFastScale = false
            calmPairs = 0
            return false
        }
        guard metrics.sampleCount >= 16 else {
            if isFastScale {
                calmPairs += 1
                if calmPairs >= Self.exitHoldPairs {
                    isFastScale = false
                    calmPairs = 0
                }
            }
            return isFastScale
        }
        let coherentPan = metrics.coherence >= Self.minimumCoherence
        if isFastScale {
            if metrics.p80 <= Self.exitPanRatio || !coherentPan {
                calmPairs += 1
                if calmPairs >= Self.exitHoldPairs {
                    isFastScale = false
                    calmPairs = 0
                }
            } else {
                calmPairs = 0
            }
        } else if metrics.p80 >= Self.enterPanRatio && coherentPan {
            isFastScale = true
            calmPairs = 0
        }
        return isFastScale
    }
}

/// Zero-lag `3×2` tiled 2D phase-correlation fast-pan predictor (Kuglin & Hines 1975; Foroosh et al.
/// IEEE TPAMI 2002; Bolme et al. CVPR 2010 PSR; Fischler & Bolles CACM 1981 consensus) using Apple
/// `Accelerate` (`vDSP_fft2d_zript`, zero per-pair heap allocations, ~0.09 ms steady-state on Apple Silicon).
/// Predicts coherent camera pans on the current `(previous, current)` 1056p/1080p pair before VT submission
/// so onset frames enter 720p Flow Scale without 1-frame lag, while leaving steady-state hold and exit
/// hysteresis under authoritative `VTMotionEstimationSession` (`FastPanGuard.measure`) control.
final class FastPanPreSwitchEstimator {
    static let tilesX = 3
    static let tilesY = 2
    static let tileCount = tilesX * tilesY
    static let tileWidth = 64
    static let tileHeight = 32
    static let log2Width: vDSP_Length = 6  // 64
    static let log2Height: vDSP_Length = 5  // 32
    static let halfTileWidth = tileWidth / 2  // 32
    static let complexCount = tileHeight * halfTileWidth  // 1024
    static let gridWidth = tilesX * tileWidth  // 192
    static let gridHeight = tilesY * tileHeight  // 64
    /// Minimum Peak-to-Sidelobe Ratio (Bolme et al. CVPR 2010) for a tile correlation peak to be trusted.
    static let minimumPSR: Float = 6.5
    /// Minimum tile speed (fraction of frame max dimension) considered a moving tile (~38 px @ 4K).
    static let movingTileMinRatio: Float = 0.010
    /// Minimum cosine similarity between two agreeing fast tiles (~31.8 deg).
    static let consensusMinCosine: Float = 0.85
    /// Minimum speed ratio `min(m1, m2) / max(m1, m2)` between two agreeing fast tiles.
    static let consensusMinSpeedRatio: Float = 0.50
    /// Minimum fraction of fast tiles that must belong to the dominant coherent direction cluster.
    static let minimumInlierShare: Float = 0.60

    struct FrameKey: Equatable {
        let bufferID: ObjectIdentifier
        let sequence: Int64
        let ptsValue: Int64
        let ptsTimescale: Int32
        let width: Int
        let height: Int
    }

    struct TileEstimate: Sendable, Equatable {
        let dxNorm: Float
        let dyNorm: Float
        let magNorm: Float
        let psr: Float
    }

    struct Estimate: Sendable, Equatable {
        static let calm = Estimate(
            shouldPreSwitch: false, representativePanRatio: 0, inlierCount: 0,
            fastTileCount: 0, movingTileCount: 0, inlierShare: 0, tiles: [])

        let shouldPreSwitch: Bool
        let representativePanRatio: Float
        let inlierCount: Int
        let fastTileCount: Int
        let movingTileCount: Int
        let inlierShare: Float
        let tiles: [TileEstimate]
    }

    private final class SpectrumSlot {
        var key: FrameKey?
        var valid = [Bool](repeating: false, count: tileCount)
        var real = [Float](repeating: 0, count: tileCount * complexCount)
        var imag = [Float](repeating: 0, count: tileCount * complexCount)
    }

    private let fftSetup: FFTSetup?
    private let hann2D: [Float]
    private let slots: [SpectrumSlot] = [SpectrumSlot(), SpectrumSlot()]
    private var nextSlot = 0
    private var gridLuma = [Float](repeating: 0, count: gridWidth * gridHeight)
    private var tmpReal = [Float](repeating: 0, count: max(tileHeight, halfTileWidth))
    private var tmpImag = [Float](repeating: 0, count: max(tileHeight, halfTileWidth))
    private var crossReal = [Float](repeating: 0, count: complexCount)
    private var crossImag = [Float](repeating: 0, count: complexCount)
    private var crossMag = [Float](repeating: 0, count: complexCount)
    private var corrMap = [Float](repeating: 0, count: tileWidth * tileHeight)
    private var cachedSampleSize = VideoSize(width: 0, height: 0)
    private var sampleX0 = [Int](repeating: 0, count: gridWidth)
    private var sampleX1 = [Int](repeating: 0, count: gridWidth)
    private var sampleY0 = [Int](repeating: 0, count: gridHeight)
    private var sampleY1 = [Int](repeating: 0, count: gridHeight)

    init() {
        self.fftSetup = vDSP_create_fftsetup(max(Self.log2Width, Self.log2Height), FFTRadix(kFFTRadix2))
        var window = [Float](repeating: 0, count: Self.tileWidth * Self.tileHeight)
        let twoPi = 2.0 * Float.pi
        for y in 0..<Self.tileHeight {
            let wy = 0.5 - 0.5 * cos(twoPi * Float(y) / Float(Self.tileHeight - 1))
            for x in 0..<Self.tileWidth {
                let wx = 0.5 - 0.5 * cos(twoPi * Float(x) / Float(Self.tileWidth - 1))
                window[y * Self.tileWidth + x] = wy * wx
            }
        }
        self.hann2D = window
    }

    deinit {
        if let fftSetup { vDSP_destroy_fftsetup(fftSetup) }
    }

    func reset() {
        for slot in slots { slot.key = nil }
        nextSlot = 0
    }

    func estimate(
        previousFrame: VideoFrame, previousLow: CVReadOnlyPixelBuffer,
        currentFrame: VideoFrame, currentLow: CVReadOnlyPixelBuffer
    ) -> Estimate {
        guard fftSetup != nil, previousFrame.pixelBuffer !== currentFrame.pixelBuffer else { return .calm }
        let prevInfo = prepareSlot(
            for: previousFrame, low: previousLow, preserving: nil)
        guard let prevInfo else { return .calm }
        let currInfo = prepareSlot(
            for: currentFrame, low: currentLow, preserving: prevInfo.slot)
        guard let currInfo, prevInfo.width == currInfo.width, prevInfo.height == currInfo.height else { return .calm }
        return correlateSlots(
            prevSlot: prevInfo.slot, currSlot: currInfo.slot,
            width: currInfo.width, height: currInfo.height)
    }

    func estimate(
        previousKey: FrameKey, previousLuma: UnsafePointer<UInt8>, previousBytesPerRow: Int,
        currentKey: FrameKey, currentLuma: UnsafePointer<UInt8>, currentBytesPerRow: Int
    ) -> Estimate {
        guard fftSetup != nil,
            previousKey.width == currentKey.width, previousKey.height == currentKey.height,
            previousKey.width >= Self.gridWidth, previousKey.height >= Self.gridHeight,
            previousBytesPerRow >= previousKey.width, currentBytesPerRow >= currentKey.width
        else { return .calm }
        let prevSlot = ensureSlot(
            for: previousKey, lumaBase: previousLuma, width: previousKey.width, height: previousKey.height,
            bytesPerRow: previousBytesPerRow, preserving: nil)
        let currSlot = ensureSlot(
            for: currentKey, lumaBase: currentLuma, width: currentKey.width, height: currentKey.height,
            bytesPerRow: currentBytesPerRow, preserving: prevSlot)
        return correlateSlots(
            prevSlot: prevSlot, currSlot: currSlot, width: currentKey.width, height: currentKey.height)
    }

    private func prepareSlot(
        for frame: VideoFrame, low: CVReadOnlyPixelBuffer, preserving protectedSlot: Int?
    ) -> (slot: Int, width: Int, height: Int)? {
        low.withUnsafeBuffer { pixel in
            let format = CVPixelBufferGetPixelFormatType(pixel)
            guard
                format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                CVPixelBufferGetPlaneCount(pixel) >= 1
            else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixel, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixel, 0)
            guard width >= Self.gridWidth, height >= Self.gridHeight else { return nil }
            let key = FrameKey(
                bufferID: ObjectIdentifier(frame.pixelBuffer),
                sequence: frame.sequence,
                ptsValue: frame.presentationTime.value,
                ptsTimescale: frame.presentationTime.timescale,
                width: width, height: height)
            for i in 0..<slots.count where slots[i].key == key {
                return (i, width, height)
            }
            guard CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0)
            guard bytesPerRow >= width,
                let base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0)?.assumingMemoryBound(to: UInt8.self)
            else { return nil }
            let slot = ensureSlot(
                for: key, lumaBase: base, width: width, height: height,
                bytesPerRow: bytesPerRow, preserving: protectedSlot)
            return (slot, width, height)
        }
    }

    private func ensureSlot(
        for key: FrameKey, lumaBase: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
        preserving protectedSlot: Int?
    ) -> Int {
        for i in 0..<slots.count where slots[i].key == key { return i }
        var target = nextSlot
        if let protectedSlot, target == protectedSlot {
            target = (protectedSlot + 1) % slots.count
        }
        nextSlot = (target + 1) % slots.count
        computeSpectrum(
            into: target, key: key, lumaBase: lumaBase, width: width, height: height, bytesPerRow: bytesPerRow)
        return target
    }

    private func computeSpectrum(
        into slotIndex: Int, key: FrameKey, lumaBase: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int
    ) {
        guard let fftSetup else { return }
        // 2×2 cell-interior box average from `width × height` NV12 luma plane into `192 × 64`
        // using cached per-size coordinate tables (0.02 ms on GPU-written IOSurface).
        let gw = Self.gridWidth
        let gh = Self.gridHeight
        if cachedSampleSize.width != width || cachedSampleSize.height != height {
            let scaleY = Float(height - 1) / Float(gh * 4 - 1)
            let scaleX = Float(width - 1) / Float(gw * 4 - 1)
            for gx in 0..<gw {
                sampleX0[gx] = Int(Float(gx * 4 + 1) * scaleX)
                sampleX1[gx] = Int(Float(gx * 4 + 3) * scaleX)
            }
            for gy in 0..<gh {
                sampleY0[gy] = Int(Float(gy * 4 + 1) * scaleY)
                sampleY1[gy] = Int(Float(gy * 4 + 3) * scaleY)
            }
            cachedSampleSize = VideoSize(width: width, height: height)
        }
        let inv4: Float = 1.0 / (4.0 * 255.0)
        gridLuma.withUnsafeMutableBufferPointer { gBuf in
            guard let gPtr = gBuf.baseAddress else { return }
            sampleX0.withUnsafeBufferPointer { x0Buf in
                sampleX1.withUnsafeBufferPointer { x1Buf in
                    sampleY0.withUnsafeBufferPointer { y0Buf in
                        sampleY1.withUnsafeBufferPointer { y1Buf in
                            guard let sx0 = x0Buf.baseAddress, let sx1 = x1Buf.baseAddress,
                                let sy0 = y0Buf.baseAddress, let sy1 = y1Buf.baseAddress
                            else { return }
                            for gy in 0..<gh {
                                let r0 = lumaBase.advanced(by: sy0[gy] * bytesPerRow)
                                let r1 = lumaBase.advanced(by: sy1[gy] * bytesPerRow)
                                let dstRow = gPtr.advanced(by: gy * gw)
                                for gx in 0..<gw {
                                    let x0 = sx0[gx]
                                    let x1 = sx1[gx]
                                    let sum = Int(r0[x0]) &+ Int(r0[x1]) &+ Int(r1[x0]) &+ Int(r1[x1])
                                    dstRow[gx] = Float(sum) * inv4
                                }
                            }
                        }
                    }
                }
            }
        }

        let slot = slots[slotIndex]
        slot.key = key
        let tw = Self.tileWidth
        let th = Self.tileHeight
        let hw = Self.halfTileWidth
        let cc = Self.complexCount
        hann2D.withUnsafeBufferPointer { wBuf in
            guard let wPtr = wBuf.baseAddress else { return }
            gridLuma.withUnsafeBufferPointer { gBuf in
                guard let gPtr = gBuf.baseAddress else { return }
                tmpReal.withUnsafeMutableBufferPointer { tRBuf in
                    guard let tR = tRBuf.baseAddress else { return }
                    tmpImag.withUnsafeMutableBufferPointer { tIBuf in
                        guard let tI = tIBuf.baseAddress else { return }
                        var tmpSplit = DSPSplitComplex(realp: tR, imagp: tI)
                        slot.real.withUnsafeMutableBufferPointer { rBuf in
                            guard let rBase = rBuf.baseAddress else { return }
                            slot.imag.withUnsafeMutableBufferPointer { iBuf in
                                guard let iBase = iBuf.baseAddress else { return }
                                for ty in 0..<Self.tilesY {
                                    for tx in 0..<Self.tilesX {
                                        let tileIdx = ty * Self.tilesX + tx
                                        let baseOff = tileIdx * cc
                                        let rOut = rBase.advanced(by: baseOff)
                                        let iOut = iBase.advanced(by: baseOff)
                                        let ox = tx * tw
                                        let oy = ty * th
                                        var sum: Float = 0
                                        for y in 0..<th {
                                            let row = gPtr.advanced(by: (oy + y) * gw + ox)
                                            for x in 0..<tw { sum += row[x] }
                                        }
                                        let mean = sum / Float(tw * th)
                                        var varSum: Float = 0
                                        for y in 0..<th {
                                            let row = gPtr.advanced(by: (oy + y) * gw + ox)
                                            let wRow = wPtr.advanced(by: y * tw)
                                            let rRow = rOut.advanced(by: y * hw)
                                            let iRow = iOut.advanced(by: y * hw)
                                            for x in 0..<hw {
                                                let v0 = (row[2 * x] - mean) * wRow[2 * x]
                                                let v1 = (row[2 * x + 1] - mean) * wRow[2 * x + 1]
                                                varSum += v0 * v0 + v1 * v1
                                                rRow[x] = v0
                                                iRow[x] = v1
                                            }
                                        }
                                        let std = sqrt(varSum / Float(tw * th))
                                        if std < 1e-3 {
                                            slot.valid[tileIdx] = false
                                            continue
                                        }
                                        slot.valid[tileIdx] = true
                                        var split = DSPSplitComplex(realp: rOut, imagp: iOut)
                                        vDSP_fft2d_zript(
                                            fftSetup, &split, 1, hw, &tmpSplit,
                                            Self.log2Width, Self.log2Height, FFTDirection(kFFTDirection_Forward))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func correlateSlots(prevSlot: Int, currSlot: Int, width: Int, height: Int) -> Estimate {
        guard let fftSetup else { return .calm }
        let slotA = slots[prevSlot]
        let slotB = slots[currSlot]
        let tw = Self.tileWidth
        let th = Self.tileHeight
        let hw = Self.halfTileWidth
        let cc = Self.complexCount
        let maxDim = Float(max(1, max(width, height)))
        let scaleXNorm = Float(width) / (maxDim * Float(tw * Self.tilesX))
        let scaleYNorm = Float(height) / (maxDim * Float(th * Self.tilesY))

        var tiles: [TileEstimate] = []
        tiles.reserveCapacity(Self.tileCount)

        tmpReal.withUnsafeMutableBufferPointer { tRBuf in
            guard let tR = tRBuf.baseAddress else { return }
            tmpImag.withUnsafeMutableBufferPointer { tIBuf in
                guard let tI = tIBuf.baseAddress else { return }
                var tmpSplit = DSPSplitComplex(realp: tR, imagp: tI)
                crossReal.withUnsafeMutableBufferPointer { cRBuf in
                    guard let cR = cRBuf.baseAddress else { return }
                    crossImag.withUnsafeMutableBufferPointer { cIBuf in
                        guard let cI = cIBuf.baseAddress else { return }
                        crossMag.withUnsafeMutableBufferPointer { cMBuf in
                            guard let cM = cMBuf.baseAddress else { return }
                            corrMap.withUnsafeMutableBufferPointer { mBuf in
                                guard let mPtr = mBuf.baseAddress else { return }
                                for tileIdx in 0..<Self.tileCount {
                                    guard slotA.valid[tileIdx], slotB.valid[tileIdx] else {
                                        tiles.append(TileEstimate(dxNorm: 0, dyNorm: 0, magNorm: 0, psr: 0))
                                        continue
                                    }
                                    let off = tileIdx * cc
                                    var magSum: Float = 0
                                    slotA.real.withUnsafeBufferPointer { aRBuf in
                                        slotA.imag.withUnsafeBufferPointer { aIBuf in
                                            slotB.real.withUnsafeBufferPointer { bRBuf in
                                                slotB.imag.withUnsafeBufferPointer { bIBuf in
                                                    guard let aRBase = aRBuf.baseAddress,
                                                        let aIBase = aIBuf.baseAddress,
                                                        let bRBase = bRBuf.baseAddress,
                                                        let bIBase = bIBuf.baseAddress
                                                    else { return }
                                                    let aR = aRBase.advanced(by: off)
                                                    let aI = aIBase.advanced(by: off)
                                                    let bR = bRBase.advanced(by: off)
                                                    let bI = bIBase.advanced(by: off)

                                                    // Special pure-real DC/Nyquist elements (vDSP.h:1367-1370).
                                                    let p00 = aR[0] * bR[0]
                                                    let p0N = aI[0] * bI[0]
                                                    let pN0 = aR[hw] * bR[hw]
                                                    let pNN = aI[hw] * bI[hw]
                                                    cR[0] = p00
                                                    cI[0] = p0N
                                                    cR[hw] = pN0
                                                    cI[hw] = pNN
                                                    magSum += abs(p00) + abs(p0N) + abs(pN0) + abs(pNN)

                                                    // Vertically packed col k0=0 (in realp) and k0=N0/2 (in imagp) (vDSP.h:1374-1380).
                                                    for k1 in 1..<(th / 2) {
                                                        let i0 = (2 * k1) * hw
                                                        let i1 = (2 * k1 + 1) * hw
                                                        let ar0 = aR[i0]
                                                        let ai0 = aR[i1]
                                                        let br0 = bR[i0]
                                                        let bi0 = bR[i1]
                                                        let xr0 = ar0 * br0 + ai0 * bi0
                                                        let xi0 = ai0 * br0 - ar0 * bi0
                                                        let m0 = (xr0 * xr0 + xi0 * xi0).squareRoot()
                                                        cR[i0] = xr0
                                                        cR[i1] = xi0
                                                        cM[i0] = m0
                                                        magSum += m0

                                                        let arN = aI[i0]
                                                        let aiN = aI[i1]
                                                        let brN = bI[i0]
                                                        let biN = bI[i1]
                                                        let xrN = arN * brN + aiN * biN
                                                        let xiN = aiN * brN - arN * biN
                                                        let mN = (xrN * xrN + xiN * xiN).squareRoot()
                                                        cI[i0] = xrN
                                                        cI[i1] = xiN
                                                        cM[i1] = mN
                                                        magSum += mN
                                                    }

                                                    // Regular complex interior bins k1=0..<N1, k0=1..<N0/2 (vDSP.h:1383-1388).
                                                    for k1 in 0..<th {
                                                        let row = k1 * hw
                                                        for k0 in 1..<hw {
                                                            let idx = row + k0
                                                            let ar = aR[idx]
                                                            let ai = aI[idx]
                                                            let br = bR[idx]
                                                            let bi = bI[idx]
                                                            let xr = ar * br + ai * bi
                                                            let xi = ai * br - ar * bi
                                                            let m = (xr * xr + xi * xi).squareRoot()
                                                            cR[idx] = xr
                                                            cI[idx] = xi
                                                            cM[idx] = m
                                                            magSum += m
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }

                                    let binCount = Float(th * hw)
                                    let eps = max(1e-6, 0.15 * (magSum / binCount))
                                    cR[0] /= abs(cR[0]) + eps
                                    cI[0] /= abs(cI[0]) + eps
                                    cR[hw] /= abs(cR[hw]) + eps
                                    cI[hw] /= abs(cI[hw]) + eps
                                    for k1 in 1..<(th / 2) {
                                        let i0 = (2 * k1) * hw
                                        let i1 = (2 * k1 + 1) * hw
                                        let inv0 = 1.0 / (cM[i0] + eps)
                                        cR[i0] *= inv0
                                        cR[i1] *= inv0
                                        let invN = 1.0 / (cM[i1] + eps)
                                        cI[i0] *= invN
                                        cI[i1] *= invN
                                    }
                                    for k1 in 0..<th {
                                        let row = k1 * hw
                                        for k0 in 1..<hw {
                                            let idx = row + k0
                                            let inv = 1.0 / (cM[idx] + eps)
                                            cR[idx] *= inv
                                            cI[idx] *= inv
                                        }
                                    }

                                    var split = DSPSplitComplex(realp: cR, imagp: cI)
                                    vDSP_fft2d_zript(
                                        fftSetup, &split, 1, hw, &tmpSplit,
                                        Self.log2Width, Self.log2Height, FFTDirection(kFFTDirection_Inverse))

                                    var peak: Float = -Float.greatestFiniteMagnitude
                                    var peakX = 0
                                    var peakY = 0
                                    var totS: Float = 0
                                    var totSS: Float = 0
                                    for y in 0..<th {
                                        let srcRow = y * hw
                                        let dstRow = y * tw
                                        for x in 0..<hw {
                                            let v0 = cR[srcRow + x]
                                            let v1 = cI[srcRow + x]
                                            mPtr[dstRow + 2 * x] = v0
                                            mPtr[dstRow + 2 * x + 1] = v1
                                            totS += v0 + v1
                                            totSS += v0 * v0 + v1 * v1
                                            if v0 > peak {
                                                peak = v0
                                                peakX = 2 * x
                                                peakY = y
                                            }
                                            if v1 > peak {
                                                peak = v1
                                                peakX = 2 * x + 1
                                                peakY = y
                                            }
                                        }
                                    }

                                    func subpixelOffset(_ vm: Float, _ v0: Float, _ vp: Float) -> Float {
                                        let denom = vm - 2 * v0 + vp
                                        guard abs(denom) > 1e-9 else { return 0 }
                                        return max(-0.5, min(0.5, 0.5 * (vm - vp) / denom))
                                    }
                                    let xm = (peakX + tw - 1) % tw
                                    let xp = (peakX + 1) % tw
                                    let ym = (peakY + th - 1) % th
                                    let yp = (peakY + 1) % th
                                    let sx = subpixelOffset(mPtr[peakY * tw + xm], peak, mPtr[peakY * tw + xp])
                                    let sy = subpixelOffset(mPtr[ym * tw + peakX], peak, mPtr[yp * tw + peakX])
                                    let rawDX = Float(peakX) + sx
                                    let rawDY = Float(peakY) + sy
                                    let dx = rawDX > Float(tw / 2) ? rawDX - Float(tw) : rawDX
                                    let dy = rawDY > Float(th / 2) ? rawDY - Float(th) : rawDY

                                    var exS: Float = 0
                                    var exSS: Float = 0
                                    for oy in -2...2 {
                                        let yy = (peakY + oy + th) % th
                                        let row = yy * tw
                                        for ox in -2...2 {
                                            let xx = (peakX + ox + tw) % tw
                                            let v = mPtr[row + xx]
                                            exS += v
                                            exSS += v * v
                                        }
                                    }
                                    let slN = Float(tw * th - 25)
                                    let slMean = (totS - exS) / slN
                                    let slVar = max(0, (totSS - exSS) / slN - slMean * slMean)
                                    let psr = (peak - slMean) / (slVar.squareRoot() + 1e-6)
                                    let dxN = -dx * scaleXNorm
                                    let dyN = -dy * scaleYNorm
                                    let magN = (dxN * dxN + dyN * dyN).squareRoot()
                                    tiles.append(TileEstimate(dxNorm: dxN, dyNorm: dyN, magNorm: magN, psr: psr))
                                }
                            }
                        }
                    }
                }
            }
        }

        return Self.classify(tiles: tiles)
    }

    static func classify(tiles: [TileEstimate]) -> Estimate {
        var fastTiles: [TileEstimate] = []
        fastTiles.reserveCapacity(tiles.count)
        var movingTileCount = 0
        for tile in tiles where tile.psr >= minimumPSR {
            if tile.magNorm >= movingTileMinRatio { movingTileCount += 1 }
            if tile.magNorm >= FastPanGuard.coherenceMinPanRatio { fastTiles.append(tile) }
        }
        guard fastTiles.count >= 2 else {
            return Estimate(
                shouldPreSwitch: false, representativePanRatio: 0, inlierCount: 0,
                fastTileCount: fastTiles.count, movingTileCount: movingTileCount, inlierShare: 0, tiles: tiles)
        }
        var bestCluster: [TileEstimate] = []
        var bestPSRSum: Float = 0
        for seed in fastTiles {
            var cluster: [TileEstimate] = []
            var psrSum: Float = 0
            for cand in fastTiles {
                let cosSim =
                    (seed.dxNorm * cand.dxNorm + seed.dyNorm * cand.dyNorm)
                    / (seed.magNorm * cand.magNorm + 1e-8)
                let speedRatio = min(seed.magNorm, cand.magNorm) / (max(seed.magNorm, cand.magNorm) + 1e-8)
                if cosSim >= consensusMinCosine && speedRatio >= consensusMinSpeedRatio {
                    cluster.append(cand)
                    psrSum += cand.psr
                }
            }
            if cluster.count > bestCluster.count
                || (cluster.count == bestCluster.count && psrSum > bestPSRSum)
            {
                bestCluster = cluster
                bestPSRSum = psrSum
            }
        }
        let inlierCount = bestCluster.count
        let inlierShare = Float(inlierCount) / Float(fastTiles.count)
        let sortedMags = bestCluster.map(\.magNorm).sorted()
        let representativePanRatio = inlierCount >= 2 ? sortedMags[inlierCount - 2] : 0
        let enoughSceneMoving = inlierCount >= 3 || movingTileCount >= 3
        let shouldPreSwitch =
            inlierCount >= 2 && inlierShare >= minimumInlierShare && enoughSceneMoving
            && representativePanRatio >= AdaptiveFlowScaleController.enterPanRatio
        return Estimate(
            shouldPreSwitch: shouldPreSwitch, representativePanRatio: representativePanRatio,
            inlierCount: inlierCount, fastTileCount: fastTiles.count, movingTileCount: movingTileCount,
            inlierShare: inlierShare, tiles: tiles)
    }
}

protocol VideoProcessingStage: Actor {
    func process(
        _ frame: VideoFrame, resetHistory: InterpolationReset, contentDuration: CMTime?, schedulingInterval: CMTime?,
        contentWork: Double, contentHitch: Bool, phaseSlipOffset: CMTime, expiredPhaseSlipOffset: CMTime,
        emit: @escaping @Sendable (PresentationFrame) -> Void) async throws
    func reconfigure(to settings: SessionDraft) async
    func reset() async
}

struct ProcessingPlan: Sendable, Equatable {
    let input: VideoSize
    let output: VideoSize
    let backend: ProcessingBackend
    let multiplier: Int
    let spatial: Bool

    static func make(size: VideoSize, settings: SessionDraft) throws -> ProcessingPlan {
        let adaptiveWindow = settings.source == .window && settings.windowResolution == .adaptive
        let nativeWindow = settings.source == .window && settings.windowResolution == .nativePixels
        let fits =
            size.width <= 3840 && size.height <= 2160
            || adaptiveWindow && size.width <= 2160 && size.height <= 3840
            || nativeWindow && size.width > 0 && size.height > 0 && max(size.width, size.height) <= 3840
                && size.pixels <= InputPreset.uhd4K.size.pixels
        guard size.width > 0, size.height > 0, fits else {
            throw PipelineError(
                AppText("输入分辨率无效或超出 4K 上限。", "The input resolution is invalid or exceeds the 4K limit."))
        }
        let output = settings.upscaling == .off ? size : settings.outputPreset.size(for: size)
        if settings.upscaling != .off {
            guard settings.outputPreset.canUpscale(from: size) else {
                throw PipelineError(
                    AppText(
                        "放大目标需大于输入且不超过 4K；原尺寸补帧请关闭超分",
                        "Choose an upscaling target larger than the input and no higher than 4K. Turn off upscaling to keep the source resolution."
                    ))
            }
            guard let device = MTLCreateSystemDefaultDevice(), MTLFXSpatialScalerDescriptor.supportsDevice(device)
            else {
                throw PipelineError(AppText("当前进程无法使用 MetalFX Spatial", "MetalFX Spatial is unavailable for this app."))
            }
        }
        let multiplier = settings.interpolation.rawValue
        if settings.backend == .opticalFlow && multiplier > 2 {
            throw PipelineError(
                AppText("光流原尺寸重建当前只验证2×，请选择30→60", "Native optical flow supports 2×. Select the 30 → 60 option."))
        }
        var backend = settings.backend
        if multiplier > 1 {
            let lowLatencyFits = HybridInterpolator.supportsLowLatencySize(
                size, interpolatedFrames: multiplier > 2 ? 2 : 1)
            if backend == .automatic {
                let fourK = size == InputPreset.uhd4K.size
                let fourKWindow = settings.source == .window && fourK
                if (adaptiveWindow || nativeWindow || fourKWindow) && multiplier == 2 {
                    backend = .opticalFlow
                } else if lowLatencyFits {
                    backend = .lowLatency
                } else if multiplier == 2 && size.width >= 64 && size.height >= 64 && size.width.isMultiple(of: 2)
                    && size.height.isMultiple(of: 2)
                {
                    backend = .opticalFlow
                } else {
                    backend = .frameRateConversion
                }
            }
            if backend == .lowLatency && !lowLatencyFits {
                throw PipelineError(
                    AppText(
                        "\(size) 超出本机 VT 低延迟输入范围；请选择自动或原尺寸 FRC",
                        "\(size) exceeds the input limit for VideoToolbox Low Latency on this Mac. Choose Automatic or Native FRC."
                    ))
            }
            if backend == .frameRateConversion && !VTFrameRateConversionConfiguration.isSupported {
                throw PipelineError(
                    AppText("本机不支持普通 VT 帧率转换", "This Mac does not support VideoToolbox frame rate conversion."))
            }
        }
        return ProcessingPlan(
            input: size, output: output, backend: backend,
            multiplier: multiplier, spatial: settings.upscaling == .metalFXSpatial)
    }
    var title: AppText {
        let effect: AppText
        if multiplier == 1 {
            effect = AppText("直通", "Passthrough")
        } else if backend == .opticalFlow {
            effect = AppText("原尺寸光流补帧 2×", "Native Optical Flow 2×")
        } else if backend == .lowLatency {
            effect = AppText("VT 低延迟 \(multiplier)×", "VideoToolbox Low Latency \(multiplier)×")
        } else {
            effect = AppText("VideoToolbox 原尺寸补帧 \(multiplier)×", "VideoToolbox Native Interpolation \(multiplier)×")
        }
        return spatial ? AppText("\(effect.chinese) → MetalFX Spatial", "\(effect.english) → MetalFX Spatial") : effect
    }
}

actor FrameProcessor: VideoProcessingStage {
    /// Enable `HybridInterpolator` for even-sized 2× window capture (`PLAYGLIDE_WINDOW_HYBRID=0` opts out).
    static let windowHybridEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_WINDOW_HYBRID"] != "0"

    /// Enable `HybridInterpolator` for <=1080p 2× inputs (`⌘1` 1:1 zero-copy hybrid + `⌘2` 720p ANE SRAM fast path;
    /// `PLAYGLIDE_HYBRID_1080P=0` reverts to bare VideoToolbox Low Latency for A/B rollback).
    static let hybrid1080pEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_1080P"] != "0"

    /// Hot-toggle MetalFX Spatial upscaling / output preset without tearing down VideoToolbox sessions,
    /// hybrid/flow interpolators, or pixel buffer pools (`PLAYGLIDE_SPATIAL_HOT_TOGGLE=0` restores full rebuild).
    static let spatialHotToggleEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SPATIAL_HOT_TOGGLE"] != "0"

    /// Reuse IOSurface-backed inputs zero-copy for bare VideoToolbox LowLatency / FRC when format, size,
    /// row alignment, and color attachments match, and copy SDR FRC outputs via `copyReadOnly` without GPU wait
    /// (`PLAYGLIDE_ZERO_COPY_VT_INPUT=0` restores legacy copies for A/B rollback).
    static let zeroCopyVTInputEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_ZERO_COPY_VT_INPUT"] != "0"

    /// Opt-in 60→120 (2×) interpolation on 60 Hz capture formats (`PLAYGLIDE_60_TO_120_ON_60HZ=1`);
    /// default keeps 30↔60 dynamic 1× menu passthrough on 60 Hz formats while 120 Hz capture formats
    /// (1440p120 / 1080p120) run 60→120 and 40→120 automatically.
    static let sixtyToOneTwentyOnSixtyHzEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_60_TO_120_ON_60HZ"] == "1"

    static func supportsWindowHybrid(
        size: VideoSize, settings: SessionDraft,
        windowHybridAllowed: Bool = FrameProcessor.windowHybridEnabled
    ) -> Bool {
        windowHybridAllowed && settings.source == .window && settings.backend == .automatic
            && settings.interpolation == .double && size.width >= 64 && size.height >= 64
            && size.width.isMultiple(of: 2) && size.height.isMultiple(of: 2)
    }

    static func supportsLowLatencyHybrid(
        size: VideoSize, settings: SessionDraft,
        hybrid1080pAllowed: Bool = FrameProcessor.hybrid1080pEnabled,
        windowHybridAllowed: Bool = FrameProcessor.windowHybridEnabled
    ) -> Bool {
        hybrid1080pAllowed && settings.backend == .automatic && settings.interpolation == .double
            && size.width >= 64 && size.height >= 64 && size.width.isMultiple(of: 2)
            && size.height.isMultiple(of: 2)
            && (settings.source != .window
                || supportsWindowHybrid(size: size, settings: settings, windowHybridAllowed: windowHybridAllowed))
    }

    private var settings: SessionDraft
    private let generation: UUID
    private let mailbox: FrameMailbox
    nonisolated let usesUserInteractiveQueue: Bool
    private let executorQueue: DispatchSerialQueue
    private let preferFlowTextureViews: Bool
    private let preservesFlowHDR10: Bool
    private let allow120HzCapture: Bool
    private let windowHybridAllowed: Bool
    private let hybrid1080pAllowed: Bool
    private let boundedMotionWaitEnabled: Bool
    private let preserveContinuousClockEnabled: Bool
    private let spatialHotToggleEnabled: Bool
    private let zeroCopyVTInputEnabled: Bool
    private let adaptiveFlowScalePreSwitchEnabled: Bool
    private var usesStableWindowCadence: Bool
    private var plan: ProcessingPlan?
    private var processor: VTFrameProcessor?
    private var flowInterpolator: FlowInterpolator?
    /// Automatic 1440p/4K 2×: native originals with VT midpoints from downscaled copies. Chosen over
    /// Vision flow on 2026-11-21 for straighter edges, no ghosting and steadier readiness; an explicit
    /// optical-flow backend or `PLAYGLIDE_HYBRID_VT=0` keeps the flow path.
    private var hybrid: HybridInterpolator?
    private let hybridAllowed = ProcessInfo.processInfo.environment["PLAYGLIDE_HYBRID_VT"] != "0"
    private let dynamicCadenceCapEnabled = ContentCadence.dynamicCadenceCapEnabled
    private let interactiveSixtyGuardEnabled = ContentCadence.interactiveSixtyGuardEnabled
    private var sourcePool: PixelBufferPool?
    private var sourceRowAlignment = 1
    private var destinationPool: PixelBufferPool?
    private var readOnlyOutputPool: PixelBufferPool?
    private let converter = PixelConverter()
    private var consecutiveTransientVTErrors = 0
    private var previous: (converted: VideoFrame?, original: VideoFrame)?
    private var submittedPair = false
    private var inFlight: Task<Void, Error>?
    private var resetting = false
    private var presentation = LivePresentationController()
    private var activePair: LivePairTiming?
    private var fastPanGuard = FastPanGuard()
    private var fastPanGuardWasActive = false
    private var adaptiveFlowScale = AdaptiveFlowScaleController()
    private let fastPanPreSwitch = FastPanPreSwitchEstimator()
    private var activePairUsedFastFlowScale = false

    private var isFastPanGuardEnabled: Bool {
        FastPanGuardPolicy.isEnabled(for: settings)
    }

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        executorQueue.asUnownedSerialExecutor()
    }

    func activeQoSClass() -> qos_class_t { qos_class_self() }
    var activePlan: ProcessingPlan? { plan }
    var activeBackendObjectID: ObjectIdentifier? {
        if let hybrid { return ObjectIdentifier(hybrid) }
        if let flowInterpolator { return ObjectIdentifier(flowInterpolator) }
        if let processor { return ObjectIdentifier(processor) }
        return nil
    }

    init(
        settings: SessionDraft, generation: UUID, mailbox: FrameMailbox, preferFlowTextureViews: Bool = true,
        useUserInteractiveQueue: Bool = PipelineSession.userInteractiveQoSEnabled,
        preservesFlowHDR10: Bool = FlowInterpolator.hdrPassthroughEnabled,
        allow120HzCapture: Bool = CaptureCatalog.allow120HzCaptureEnabled,
        windowHybridAllowed: Bool = FrameProcessor.windowHybridEnabled,
        hybrid1080pAllowed: Bool = FrameProcessor.hybrid1080pEnabled,
        boundedMotionWaitEnabled: Bool = HybridInterpolator.boundedMotionWaitEnabled,
        preserveContinuousClockEnabled: Bool = LivePresentationController.preserveContinuousClockEnabled,
        spatialHotToggleEnabled: Bool = FrameProcessor.spatialHotToggleEnabled,
        zeroCopyVTInputEnabled: Bool = FrameProcessor.zeroCopyVTInputEnabled,
        adaptiveFlowScalePreSwitchEnabled: Bool = HybridInterpolator.adaptiveFlowScalePreSwitchEnabled
    ) {
        self.settings = settings
        self.generation = generation
        self.mailbox = mailbox
        self.usesUserInteractiveQueue = useUserInteractiveQueue
        self.executorQueue = DispatchSerialQueue(
            label: "PlayGlide.frame.processor",
            qos: useUserInteractiveQueue ? .userInteractive : .unspecified)
        self.preferFlowTextureViews = preferFlowTextureViews
        self.preservesFlowHDR10 = preservesFlowHDR10
        self.allow120HzCapture = allow120HzCapture
        self.windowHybridAllowed = windowHybridAllowed
        self.hybrid1080pAllowed = hybrid1080pAllowed
        self.boundedMotionWaitEnabled = boundedMotionWaitEnabled
        self.preserveContinuousClockEnabled = preserveContinuousClockEnabled
        self.spatialHotToggleEnabled = spatialHotToggleEnabled
        self.zeroCopyVTInputEnabled = zeroCopyVTInputEnabled
        self.adaptiveFlowScalePreSwitchEnabled = adaptiveFlowScalePreSwitchEnabled
        usesStableWindowCadence = settings.usesStableWindowCadence
    }

    private func configure(size: VideoSize) throws {
        presentation = LivePresentationController()
        processor?.endSession()
        processor = nil
        previous = nil
        submittedPair = false
        fastPanGuard.reset()
        fastPanGuardWasActive = false
        adaptiveFlowScale.reset()
        fastPanPreSwitch.reset()
        let plan = try ProcessingPlan.make(size: size, settings: settings)
        self.plan = plan
        mailbox.mutate(generation) {
            $0.backend = AppText("准备：\(plan.title.chinese)", "Preparing: \(plan.title.english)")
            $0.opticalFlowLatencies = OpticalFlowLatencies()
        }
        flowInterpolator = nil
        hybrid = nil
        sourcePool = nil
        destinationPool = nil
        readOnlyOutputPool = nil
        let windowHybrid2x = Self.supportsWindowHybrid(
            size: size, settings: settings, windowHybridAllowed: windowHybridAllowed)
        let lowLatencyHybrid2x =
            plan.backend == .lowLatency
            && Self.supportsLowLatencyHybrid(
                size: size, settings: settings, hybrid1080pAllowed: hybrid1080pAllowed,
                windowHybridAllowed: windowHybridAllowed)
        let hybrid2x =
            (plan.backend == .opticalFlow || lowLatencyHybrid2x) && plan.multiplier == 2 && hybridAllowed
            && settings.backend == .automatic && (settings.source != .window || windowHybrid2x)
        let hybridHighRefresh =
            plan.backend == .frameRateConversion && (plan.multiplier == 3 || plan.multiplier == 4) && hybridAllowed
            && settings.backend == .automatic && settings.source != .window
            && (size == InputPreset.uhd4K.size || size == InputPreset.qhd1440.size)
        // Tall windows can pass VT's size limits and still fail during frame processing.
        let hybridHeight = settings.hybridQuality.maxLowHeight ?? (settings.source == .window ? 1080 : nil)
        if hybrid2x || hybridHighRefresh,
            let baseLow = HybridInterpolator.lowSize(
                for: size, maxHeight: plan.multiplier >= 3 ? 720 : hybridHeight,
                allowIdentity: hybrid1080pAllowed && plan.multiplier == 2)
        {
            let preferredLow = HybridInterpolator.preferredVTLowSize(for: size, baseLow: baseLow)
            let candidates = preferredLow == baseLow ? [baseLow] : [preferredLow, baseLow]
            let enablesME =
                settings.source == .window ? false : HybridInterpolator.DetailMode.configured.usesMotion
            var lastError: (any Error)?
            for low in candidates {
                do {
                    let hybrid = try HybridInterpolator(
                        size: size, low: low, multiplier: plan.multiplier, enablesMotionEstimation: enablesME)
                    hybrid.hdr10ReferencePQOverride = settings.hdrDisplayStyle == .reference ? true : nil
                    self.hybrid = hybrid
                    mailbox.mutate(generation) {
                        $0.backend = AppText(
                            "原尺寸原帧 + VT \(hybrid.low) 中间帧 \(plan.multiplier)×",
                            "Native originals + VT \(hybrid.low) interpolated frames \(plan.multiplier)×")
                    }
                    return
                } catch {
                    lastError = error
                }
            }
            // Gracefully fall back if an exotic aspect ratio is rejected by VT.
            if let lastError, !windowHybrid2x && !lowLatencyHybrid2x { throw lastError }
        }
        if plan.backend == .opticalFlow && plan.multiplier == 2 {
            try configureOpticalFlow(size: size)
            return
        }
        guard plan.multiplier > 1 else {
            mailbox.mutate(generation) { $0.backend = plan.title }
            return
        }
        let configuration: any VTFrameProcessorConfiguration
        let sourceAttributes: [String: any Sendable]
        let destinationAttributes: [String: any Sendable]
        let format: OSType
        if plan.backend == .lowLatency {
            // 2 selects the three available quarter phases; it does not mean 2x output.
            guard
                let config = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: size.width, frameHeight: size.height,
                    numberOfInterpolatedFrames: plan.multiplier > 2 ? 2 : 1)
            else {
                throw PipelineError(
                    AppText(
                        "低延迟补帧配置创建失败：\(size)，\(plan.multiplier)×",
                        "Could not configure low-latency interpolation: \(size), \(plan.multiplier)×."))
            }
            guard let pixelFormat = config.supportedPixelFormats.first else {
                throw PipelineError(AppText("处理器没有可用像素格式", "The frame processor has no available pixel formats."))
            }
            configuration = config
            sourceAttributes = config.sourcePixelBufferAttributes
            destinationAttributes = config.destinationPixelBufferAttributes
            format = pixelFormat
        } else {
            guard
                let config = VTFrameRateConversionConfiguration(
                    frameWidth: size.width, frameHeight: size.height, usePrecomputedFlow: false,
                    qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision),
                let pixelFormat = config.supportedPixelFormats.first
            else {
                throw PipelineError(
                    AppText("原尺寸帧率转换配置创建失败：\(size)", "Could not configure native frame rate conversion: \(size)."))
            }
            configuration = config
            sourceAttributes = config.sourcePixelBufferAttributes
            destinationAttributes = config.destinationPixelBufferAttributes
            format = pixelFormat
        }
        sourcePool = try PixelBufferPool(size: size, format: format, requirements: sourceAttributes)
        sourceRowAlignment = max(
            1, (sourceAttributes[kCVPixelBufferBytesPerRowAlignmentKey as String] as? NSNumber)?.intValue ?? 1)
        destinationPool = try PixelBufferPool(size: size, format: format, requirements: destinationAttributes)
        readOnlyOutputPool =
            plan.backend == .frameRateConversion
            ? try PixelBufferPool(size: size, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) : nil
        let session = VTFrameProcessor()
        try session.startSession(configuration: configuration)
        processor = session
        mailbox.mutate(generation) { $0.backend = plan.title }
    }

    private func configureOpticalFlow(size: VideoSize) throws {
        let flow = try FlowInterpolator(
            size: size, preferFlowTextureViews: preferFlowTextureViews, preservesHDR10: preservesFlowHDR10)
        flow.hdr10ReferencePQOverride = settings.hdrDisplayStyle == .reference ? true : nil
        flowInterpolator = flow
        mailbox.mutate(generation) {
            $0.backend = AppText(
                "原尺寸光流补帧 2×（运动估计 \(flow.work)）",
                "Native Optical Flow 2× (motion estimation \(flow.work))")
        }
    }

    func process(
        _ frame: VideoFrame, resetHistory: InterpolationReset, contentDuration: CMTime? = nil,
        schedulingInterval: CMTime? = nil, contentWork: Double = 0, contentHitch: Bool = false,
        phaseSlipOffset: CMTime = .zero, expiredPhaseSlipOffset: CMTime = .zero,
        emit: @escaping @Sendable (PresentationFrame) -> Void
    ) async throws {
        guard inFlight == nil, !resetting else {
            throw PipelineError(AppText("处理器正在排空在途任务", "The frame processor is draining pending work."))
        }
        // VT's sequence cancellation can finish before its native callback has retired.
        // An unstructured task does not inherit the caller's cancellation: retain/drain
        // the complete SDK operation before endSession or releasing its buffers.
        let request = Task {
            try await self.processFrame(
                frame, resetHistory: resetHistory, contentDuration: contentDuration,
                schedulingInterval: schedulingInterval, contentWork: contentWork, contentHitch: contentHitch,
                phaseSlipOffset: phaseSlipOffset, expiredPhaseSlipOffset: expiredPhaseSlipOffset, emit: emit)
        }
        inFlight = request
        do {
            try await request.value
            inFlight = nil
            try Task.checkCancellation()
        } catch {
            inFlight = nil
            throw error
        }
    }

    private func processFrame(
        _ frame: VideoFrame, resetHistory: InterpolationReset, contentDuration: CMTime?, schedulingInterval: CMTime?,
        contentWork: Double, contentHitch: Bool, phaseSlipOffset: CMTime, expiredPhaseSlipOffset: CMTime,
        emit downstream: @escaping @Sendable (PresentationFrame) -> Void
    ) async throws {
        let started = mediaHostTime()
        let pacedTime =
            phaseSlipOffset.isNumeric && CMTimeCompare(phaseSlipOffset, .zero) != 0
            ? CMTimeSubtract(frame.presentationTime, phaseSlipOffset) : frame.presentationTime
        let frame =
            CMTimeCompare(pacedTime, frame.presentationTime) == 0
            ? frame : frame.timed(at: pacedTime, duration: frame.duration)
        let ingressDropsAtStart = settings.interpolation == .off ? 0 : mailbox.ingressDropCount(generation)
        // Recovery probes exercise real native processing but publish only their current endpoint.
        let emit: @Sendable (PresentationFrame) -> Void = { output in
            if !output.generated || output.timing?.pair.probe != true { downstream(output) }
        }
        activePair = nil
        activePairUsedFastFlowScale = false
        var completed = false
        defer {
            if completed, let pair = activePair {
                let now = mediaHostTime()
                let execution = now - started + contentWork
                let inputDropped =
                    pair.evaluate && !pair.probe && execution >= LivePresentationController.minimumSevereExecution
                    && mailbox.ingressDropCount(generation) > ingressDropsAtStart
                presentation.complete(
                    pair, requiredDelay: pair.requiredDelay, execution: execution, now: now,
                    transportIntervalWhenDropping: inputDropped ? frame.duration.seconds : nil,
                    inputArrival: settings.presentationMode == .responsive ? frame.arrivalTime : nil,
                    contentHitch: contentHitch,
                    reducedLatencyScale: activePairUsedFastFlowScale)
                mailbox.mutate(generation) {
                    $0.fgHeld = presentation.held
                    $0.fgProbePairs = presentation.probes
                    $0.fgBypassedPairs = presentation.bypassedPairs
                    $0.fgHoldTransitions = presentation.transitions
                    $0.phaseSamples = presentation.sampleCount
                }
            }
            activePair = nil
        }
        if plan?.input != frame.size { try configure(size: frame.size) }
        guard let plan else { throw PipelineError(AppText("处理计划未建立", "The processing plan has not been set.")) }
        let geometryChanged = previous.map { $0.original.contentRect != frame.contentRect } ?? false
        let didReset = resetHistory != .none || geometryChanged
        if didReset {
            if resetHistory == .none {
                mailbox.recordHistoryReset(frame, reason: .contentRectChanged, generation: generation)
            }
            let retainsReadiness =
                (resetHistory == .reference || resetHistory == .continuousCadence) && !geometryChanged
            let preservesClock =
                preserveContinuousClockEnabled && resetHistory == .continuousCadence && !geometryChanged
                && (previous.map {
                    let gap = CMTimeSubtract(frame.presentationTime, $0.original.presentationTime)
                    return gap.isNumeric && gap.seconds > 0 && gap.seconds <= ContentCadence.maximumInterpolationGap
                } ?? false)
            presentation.resetTiming(
                retainingReadinessAt: retainsReadiness ? started : nil,
                preservingClock: preservesClock)
            mailbox.mutate(generation) { $0.phaseSamples = presentation.sampleCount }
            previous = nil
            submittedPair = false
            flowInterpolator?.reset()
            hybrid?.reset()
            fastPanGuard.reset()
            adaptiveFlowScale.reset()
            fastPanPreSwitch.reset()
            if fastPanGuardWasActive {
                fastPanGuardWasActive = false
                mailbox.mutate(generation) { $0.fastPanGuardActive = false }
            }
        }
        if CaptureClock.slipExpiryRebaseEnabled, !didReset,
            expiredPhaseSlipOffset.isNumeric, CMTimeCompare(expiredPhaseSlipOffset, .zero) != 0
        {
            presentation.rebaseCaptureClock(ptsShift: expiredPhaseSlipOffset.seconds)
        }
        let period = schedulingInterval?.seconds
        let anchor = presentation.anchor(
            pts: frame.presentationTime.seconds, arrival: frame.arrivalTime,
            interval: period ?? contentDuration?.seconds ?? frame.duration.seconds)
        mailbox.mutate(generation) { $0.captureJitterMilliseconds = presentation.clock.jitter * 1000 }
        if didReset, plan.multiplier > 1, let contentDuration, contentDuration.isNumeric, contentDuration.seconds > 0 {
            let sixtyHzGuard =
                interactiveSixtyGuardEnabled && dynamicCadenceCapEnabled && plan.multiplier == 2
                && settings.source != .window && ContentCadence.isSixtyHzTransport(frame.duration.seconds)
            if sixtyHzGuard || presentation.hasLearnedDelay {
                let resetDuration =
                    sixtyHzGuard
                    ? frame.duration
                    : CMTimeMultiplyByRatio(contentDuration, multiplier: 1, divisor: Int32(plan.multiplier))
                emitPassthrough(
                    frame, duration: resetDuration, anchor: anchor, plan: plan,
                    countAsPassthrough: false, activatePassthrough: false, emit: emit)
            } else {
                let duration = CMTimeMultiplyByRatio(contentDuration, multiplier: 1, divisor: Int32(plan.multiplier))
                // Show the cut/pause endpoint immediately, without interpolating across the discontinuity.
                emit(
                    packet(
                        frame.timed(at: frame.presentationTime, duration: duration), original: frame, generated: false,
                        plan: plan))
            }
        }
        if flowInterpolator != nil || hybrid != nil {
            defer { previous = (frame, frame) }
            guard let previous else {
                // Warm the first downscaled reference during the gap before frame B arrives.
                if let hybrid { _ = try? hybrid.lowFrame(frame) }
                return
            }
            let delta = CMTimeSubtract(frame.presentationTime, previous.original.presentationTime)
            guard delta.isNumeric, delta.seconds > 0, delta.seconds <= ContentCadence.maximumInterpolationGap else {
                return
            }
            if shouldPassthroughHarmonicSixty(
                delta: delta, schedulingInterval: schedulingInterval, transportDuration: frame.duration, plan: plan)
            {
                let passthroughDuration =
                    delta.seconds < frame.duration.seconds * 1.45 ? delta : (schedulingInterval ?? frame.duration)
                emitPassthrough(frame, duration: passthroughDuration, anchor: anchor, plan: plan, emit: emit)
                return
            }
            let hitchPeriod = contentHitch ? schedulingInterval : nil
            if plan.multiplier == 4 && delta.seconds < 1.0 / 31.0 && hitchPeriod == nil {
                let passthroughDuration =
                    delta.seconds < frame.duration.seconds * 1.45 ? delta : (schedulingInterval ?? frame.duration)
                emitPassthrough(frame, duration: passthroughDuration, anchor: anchor, plan: plan, emit: emit)
                return
            }
            let duration = CMTimeMultiplyByRatio(hitchPeriod ?? delta, multiplier: 1, divisor: Int32(plan.multiplier))
            let placements = ContentCadence.interpolationPlacements(
                previous: previous.original.presentationTime, current: frame.presentationTime,
                multiplier: plan.multiplier, hitchPeriod: hitchPeriod)
            beginPair(frame, anchor: anchor, interval: period ?? delta.seconds, plan: plan)
            let endpoint = frame.timed(at: frame.presentationTime, duration: duration)
            let probe = activePair?.probe == true
            let bypass = activePair?.evaluate == false
            if probe || bypass { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
            if bypass {
                completed = true
                return
            }
            guard !placements.isEmpty else {
                // A make-up pair shorter than one output interval has no room for a generated image.
                if !probe { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
                return
            }
            if let hybrid {
                do {
                    if try await hybridInterpolate(
                        hybrid, previous: previous.original, current: frame, placements: placements,
                        outputDuration: duration, multiplier: plan.multiplier, plan: plan, emit: emit)
                    {
                        consecutiveTransientVTErrors = 0
                        if !probe { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
                        completed = true
                        return
                    }
                    try configureOpticalFlow(size: frame.size)
                    self.hybrid = nil
                } catch {
                    guard !(error is CancellationError), consecutiveTransientVTErrors < 2 else { throw error }
                    consecutiveTransientVTErrors += 1
                    self.plan = nil
                    self.hybrid = nil
                    self.processor = nil
                    submittedPair = false
                    emitPassthrough(
                        frame, duration: frame.duration, anchor: anchor, plan: plan,
                        countAsPassthrough: false, activatePassthrough: false, emit: emit)
                    return
                }
            }
            if let flowInterpolator, let placement = placements.first {
                let pixel = try flowInterpolator.interpolate(
                    previous: previous.original, current: frame, phase: placement.phase)
                let generated = VideoFrame(
                    pixelBuffer: pixel,
                    presentationTime: placement.time,
                    duration: duration, sequence: frame.sequence, arrivalTime: frame.arrivalTime,
                    windowStamp: frame.windowStamp)
                var midpoint = packet(generated, original: previous.original, generated: true, plan: plan)
                midpoint.opticalFlowTiming = flowInterpolator.timing
                emit(midpoint)
                if !probe { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
                completed = true
            }
            return
        }
        if plan.multiplier == 1 {
            mailbox.mutate(generation) { $0.activeEffectiveMultiplier = 1 }
            let contentHint =
                (contentDuration?.isNumeric == true && (contentDuration?.seconds ?? 0) > 0)
                ? contentDuration?.seconds : nil
            emit(
                packet(
                    frame, original: frame, generated: false, plan: plan,
                    displayIntervalOverride: contentHint))
            return
        }
        guard let sourcePool, let destinationPool, let processor else {
            throw PipelineError(AppText("处理器未初始化", "The frame processor has not been initialized."))
        }
        if let existing = previous {
            let delta = CMTimeSubtract(frame.presentationTime, existing.original.presentationTime)
            if delta.isNumeric, delta.seconds > 0, delta.seconds <= ContentCadence.maximumInterpolationGap,
                shouldPassthroughHarmonicSixty(
                    delta: delta, schedulingInterval: schedulingInterval, transportDuration: frame.duration, plan: plan)
            {
                let passthroughDuration =
                    delta.seconds < frame.duration.seconds * 1.45 ? delta : (schedulingInterval ?? frame.duration)
                previous = (nil, frame)
                submittedPair = false
                emitPassthrough(frame, duration: passthroughDuration, anchor: anchor, plan: plan, emit: emit)
                return
            }
        }
        let converted = try prepareVTSource(frame, pool: sourcePool)
        defer { previous = (converted, frame) }
        guard let previous else { return }  // Warm up: start pacing with the first genuine generated frame.
        let previousConverted =
            try previous.converted ?? prepareVTSource(previous.original, pool: sourcePool)
        let delta = CMTimeSubtract(frame.presentationTime, previousConverted.presentationTime)
        guard delta.isNumeric, delta.seconds > 0, delta.seconds <= ContentCadence.maximumInterpolationGap else {
            return
        }
        // Do not generate above 120 fps while content cadence is being established.
        // A 30/60 stream may start on its second copy; retain the next true endpoint.
        let hitchPeriod = contentHitch ? schedulingInterval : nil
        if plan.multiplier == 4 && delta.seconds < 1.0 / 31.0 && hitchPeriod == nil {
            let passthroughDuration =
                delta.seconds < frame.duration.seconds * 1.45 ? delta : (schedulingInterval ?? frame.duration)
            submittedPair = false
            emitPassthrough(frame, duration: passthroughDuration, anchor: anchor, plan: plan, emit: emit)
            return
        }
        let outputDuration = CMTimeMultiplyByRatio(hitchPeriod ?? delta, multiplier: 1, divisor: Int32(plan.multiplier))
        beginPair(frame, anchor: anchor, interval: period ?? delta.seconds, plan: plan)
        let endpoint = frame.timed(at: frame.presentationTime, duration: outputDuration)
        let probe = activePair?.probe == true
        let bypass = activePair?.evaluate == false
        if probe || bypass { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
        if bypass {
            // FRC's internal sequential references no longer match after a bypass.
            submittedPair = false
            completed = true
            return
        }
        let placements = ContentCadence.interpolationPlacements(
            previous: previousConverted.presentationTime, current: frame.presentationTime,
            multiplier: plan.multiplier, hitchPeriod: hitchPeriod)
        guard !placements.isEmpty else {
            // FRC's sequential references no longer match after a pair without generated images.
            submittedPair = false
            if !probe { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
            return
        }
        // FRC accepts any phase. VT low latency stays on its native phases; see `lowLatencyPhases`.
        let phases =
            plan.backend == .lowLatency
            ? ContentCadence.lowLatencyPhases(count: placements.count, multiplier: plan.multiplier)
            : placements.map(\.phase)
        let pairIsHDR10 =
            preservesFlowHDR10
            && previous.original.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
            && frame.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
        let destinations = try placements.map { try destinationPool.makeVTFrame(at: $0.time, hdr10PQ: pairIsHDR10) }
        let currentVT = try vtFrame(converted)
        let previousVT = try vtFrame(previousConverted)
        if plan.backend == .frameRateConversion {
            guard let readOnlyOutputPool else {
                throw PipelineError(AppText("FRC 只读输出池未建立", "The FRC read-only output pool has not been created."))
            }
            // The frame-output overload rejects ordinary FRC on this SDK (-19740).
            // Use the documented completion API per phase, retaining its reference cache.
            for (index, destination) in destinations.enumerated() {
                let mode: VTFrameRateConversionParameters.SubmissionMode =
                    index == 0
                    ? (submittedPair ? .sequential : .random) : .sequentialReferencesUnchanged
                guard
                    let parameters = VTFrameRateConversionParameters(
                        sourceFrame: previousVT, nextFrame: currentVT, opticalFlow: nil,
                        interpolationPhase: [phases[index]], submissionMode: mode, destinationFrames: [destination])
                else {
                    throw PipelineError(AppText("FRC 逐帧参数创建失败", "Could not create FRC frame parameters."))
                }
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    processor.process(
                        parameters: parameters,
                        completionHandler: { _, error in
                            if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                        })
                }
                // Consume into a separately owned read-only buffer after native completion;
                // caller-owned FRC destination buffers must never be published while writable.
                let pixel: CVReadOnlyPixelBuffer
                if pairIsHDR10 || zeroCopyVTInputEnabled {
                    pixel = try converter.copyReadOnly(
                        from: destination.buffer, pool: readOnlyOutputPool, hdr10PQ: pairIsHDR10)
                } else {
                    pixel = try converter.render(CIImage(cvPixelBuffer: destination.buffer), pool: readOnlyOutputPool)
                }
                let video = VideoFrame(
                    pixelBuffer: pixel, presentationTime: destination.presentationTimeStamp,
                    duration: outputDuration, sequence: frame.sequence, arrivalTime: frame.arrivalTime,
                    windowStamp: frame.windowStamp)
                emit(packet(video, original: previous.original, generated: true, plan: plan))
            }
        } else {
            guard
                let parameters = VTLowLatencyFrameInterpolationParameters(
                    sourceFrame: currentVT, previousFrame: previousVT, interpolationPhase: phases,
                    destinationFrames: destinations)
            else {
                throw PipelineError(
                    AppText("低延迟逐帧参数创建失败", "Could not create low-latency interpolation frame parameters."))
            }
            var ready: [Int: VTFrameProcessorFrame.ReadOnlyFrame] = [:]
            var nextIndex = 0
            do {
                for try await output in processor.process(parameters: parameters) {
                    guard
                        let index = destinations.firstIndex(where: {
                            CMTimeCompare($0.presentationTimeStamp, output.timeStamp) == 0
                        }),
                        ready[index] == nil, index >= nextIndex
                    else {
                        throw PipelineError(
                            AppText(
                                "处理器返回重复或未知的输出时间戳", "The processor returned a duplicate or unknown output timestamp."))
                    }
                    ready[index] = output
                    while let next = ready.removeValue(forKey: nextIndex) {
                        let video = VideoFrame(
                            pixelBuffer: next.frame, presentationTime: next.timeStamp,
                            duration: outputDuration, sequence: frame.sequence, arrivalTime: frame.arrivalTime,
                            windowStamp: frame.windowStamp)
                        emit(packet(video, original: previous.original, generated: true, plan: plan))
                        nextIndex += 1
                    }
                }
                guard nextIndex == destinations.count else {
                    throw PipelineError(
                        AppText(
                            "处理器未返回预期数量的生成帧", "The processor returned an unexpected number of interpolated frames."))
                }
                consecutiveTransientVTErrors = 0
            } catch {
                guard !(error is CancellationError), consecutiveTransientVTErrors < 2 else { throw error }
                consecutiveTransientVTErrors += 1
                self.plan = nil
                self.processor?.endSession()
                self.processor = nil
                submittedPair = false
                emitPassthrough(
                    frame, duration: frame.duration, anchor: anchor, plan: plan,
                    countAsPassthrough: false, activatePassthrough: false, emit: emit)
                return
            }
        }
        submittedPair = true
        if !probe { emit(packet(endpoint, original: frame, generated: false, plan: plan)) }
        completed = true
    }

    private static func streamVTOutputs(
        _ session: VTFrameProcessor, parameters: VTLowLatencyFrameInterpolationParameters
    ) -> some AsyncSequence<VTFrameProcessorFrame.ReadOnlyFrame, any Error> {
        session.process(parameters: parameters)
    }

    /// Computes the remaining scheduling budget (in seconds) that `hybridInterpolate` can afford to wait
    /// for concurrent media-engine motion estimation after the VT midpoint is already ready.
    static func motionWaitBudget(
        pair: LivePairTiming?, midpointPTS: Double, now: Double, deferredCompose: Bool,
        audioDelayFloor: Double = 0
    ) -> Double {
        guard let pair, pair.evaluate, midpointPTS.isFinite, now.isFinite else { return 0 }
        let composeReserve = deferredCompose ? 0.0025 : 0.0045
        let effectiveDelay = max(pair.delay, audioDelayFloor.isFinite && audioDelayFloor > 0 ? audioDelayFloor : 0)
        let midpointDeadline = pair.anchor + effectiveDelay + midpointPTS - pair.sourcePTS
        let remaining = midpointDeadline - now - composeReserve
        let maximumWait = min(0.006, pair.outputInterval * 0.45)
        return max(0, min(maximumWait, remaining))
    }

    /// Streams native low-latency VT phases (0.5 for 2×; 0.25/0.5/0.75 for 4×), sharing one media-engine
    /// motion-estimation pass across all generated phases of the pair and emitting each phase as soon as ready.
    /// Returns false when a window pair can still be rendered entirely by optical flow.
    private func hybridInterpolate(
        _ hybrid: HybridInterpolator, previous: VideoFrame, current: VideoFrame,
        placements: [(phase: Float, time: CMTime)], outputDuration: CMTime, multiplier: Int,
        plan: ProcessingPlan, emit: @escaping @Sendable (PresentationFrame) -> Void
    ) async throws -> Bool {
        let started = mediaHostTime()
        _ = hybrid.drainLowFramePreparation()
        let previousLow1080 = try hybrid.lowFrame(previous)
        let currentLow1080 = try hybrid.lowFrame(current)
        let lowPreparationTiming = hybrid.drainLowFramePreparation()
        let phases = ContentCadence.lowLatencyPhases(count: placements.count, multiplier: multiplier)
        var useFastFlowScale =
            hybrid.supportsAdaptiveFlowScale && adaptiveFlowScale.isFastScale && !fastPanGuard.isActive
        var preSwitchedFastFlowScale = false
        if !useFastFlowScale && hybrid.supportsAdaptiveFlowScale && !fastPanGuard.isActive
            && adaptiveFlowScalePreSwitchEnabled
        {
            let preEstimate = fastPanPreSwitch.estimate(
                previousFrame: previous, previousLow: previousLow1080,
                currentFrame: current, currentLow: currentLow1080)
            if preEstimate.shouldPreSwitch {
                useFastFlowScale = true
                preSwitchedFastFlowScale = true
            }
        }
        var activePreviousLow = previousLow1080
        var activeCurrentLow = currentLow1080
        var activeLowSize = hybrid.low
        var activeVTSession = hybrid.session
        var destinations: [VTFrameProcessorFrame] = []
        let destinationIsHDR10 =
            hybrid.input == hybrid.low && current.pixelBuffer.withUnsafeBuffer { PixelConverter.isHDR10PQ($0) }
        if useFastFlowScale, let fastSession = hybrid.adaptiveFastSession {
            if let fastPrev = try? hybrid.fastLowFrame(previous, from: previousLow1080),
                let fastCurr = try? hybrid.fastLowFrame(current, from: currentLow1080),
                let fastDests = try? placements.map({ try hybrid.fastDestination(at: $0.time, hdr10PQ: false) })
            {
                activePreviousLow = fastPrev
                activeCurrentLow = fastCurr
                activeLowSize = HybridInterpolator.adaptiveFlowScaleSize
                activeVTSession = fastSession
                destinations = fastDests
            } else {
                useFastFlowScale = false
                preSwitchedFastFlowScale = false
            }
        }
        if !useFastFlowScale {
            destinations = try placements.map {
                try hybrid.destination(
                    at: $0.time, hdr10PQ: destinationIsHDR10, copyChromaLocationFrom: current.pixelBuffer)
            }
        }
        activePairUsedFastFlowScale = useFastFlowScale
        var previousVT: VTFrameProcessorFrame?
        var currentVT: VTFrameProcessorFrame?
        activePreviousLow.withUnsafeBuffer {
            previousVT = VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: previous.presentationTime)
        }
        activeCurrentLow.withUnsafeBuffer {
            currentVT = VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: current.presentationTime)
        }
        guard let previousVT, let currentVT,
            let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: currentVT, previousFrame: previousVT, interpolationPhase: phases,
                destinationFrames: destinations)
        else { throw PipelineError(AppText("混合插帧参数创建失败", "Could not create hybrid interpolation frame parameters.")) }
        let downscaled = mediaHostTime()
        // Submit ANE VT before kicking off auxiliary 540p downscale + media-engine motion estimation.
        let vtOutputs = Self.streamVTOutputs(activeVTSession, parameters: parameters)
        let motionHandle = hybrid.startMotionEstimation(previous: previous, current: current)
        let usesDeferredCompose =
            HybridInterpolator.deferredComposeEnabled
            && (!plan.spatial || HybridInterpolator.spatialDeferredComposeEnabled)
        var ready: [Int: (frame: VTFrameProcessorFrame.ReadOnlyFrame, vtReadyAt: Double)] = [:]
        var nextIndex = 0
        var resolvedMotion: HybridInterpolator.MotionFields?
        var awaitedMotion = false
        do {
            for try await output in vtOutputs {
                let vtReadyAt = mediaHostTime()
                guard
                    let index = destinations.firstIndex(where: {
                        CMTimeCompare($0.presentationTimeStamp, output.timeStamp) == 0
                    }),
                    ready[index] == nil, index >= nextIndex
                else {
                    throw PipelineError(
                        AppText(
                            "混合插帧返回重复或未知的输出时间戳",
                            "Hybrid interpolation returned a duplicate or unknown output timestamp."))
                }
                ready[index] = (output, vtReadyAt)
                while let entry = ready.removeValue(forKey: nextIndex) {
                    let next = entry.frame
                    var motionTimedOut = false
                    if !awaitedMotion {
                        if boundedMotionWaitEnabled {
                            let audioFloor =
                                settings.source == .captureCard && settings.audioEnabled
                                ? settings.presentationMode.audioVideoDelayFloor(multiplier: plan.multiplier) : 0
                            let budget = Self.motionWaitBudget(
                                pair: activePair, midpointPTS: next.timeStamp.seconds,
                                now: entry.vtReadyAt, deferredCompose: usesDeferredCompose,
                                audioDelayFloor: audioFloor)
                            resolvedMotion = await motionHandle?.wait(budget: budget)
                            motionTimedOut = motionHandle.map { !$0.isFinished } ?? false
                        } else {
                            resolvedMotion = await motionHandle?.value
                        }
                        awaitedMotion = true
                    } else if let latest = motionHandle?.currentBest {
                        // Multi-phase (3×/4×) pairs pick up completed bidirectional ME on later phases
                        // without blocking if phase 0 timed out early.
                        resolvedMotion = latest
                    }
                    let interpolated = mediaHostTime()
                    let hybridTiming = HybridReadinessTiming.compute(
                        submittedAt: downscaled,
                        vtReadyAt: entry.vtReadyAt,
                        motionStartedAt: resolvedMotion?.timing?.startedAt,
                        backwardFinishedAt: resolvedMotion?.timing?.backwardFinishedAt,
                        forwardFinishedAt: resolvedMotion?.timing?.forwardFinishedAt,
                        afterMotionWaitAt: interpolated,
                        timedOut: motionTimedOut,
                        downscaleDetail: nextIndex == 0 ? lowPreparationTiming : nil)
                    let fastPanBypass: Bool
                    if nextIndex == 0 {
                        let needsMetrics = isFastPanGuardEnabled || hybrid.supportsAdaptiveFlowScale
                        let panMetrics: FastPanGuard.Metrics
                        if needsMetrics, let backward = resolvedMotion?.backward {
                            panMetrics = FastPanGuard.measure(
                                backwardMotion: backward, referenceSize: hybrid.motionSize)
                        } else {
                            panMetrics = FastPanGuard.Metrics(p50: 0, p75: 0, p80: 0, coherence: 0, sampleCount: 0)
                        }
                        fastPanBypass = fastPanGuard.evaluate(metrics: panMetrics, enabled: isFastPanGuardEnabled)
                        adaptiveFlowScale.evaluate(metrics: panMetrics, enabled: hybrid.supportsAdaptiveFlowScale)
                        if fastPanBypass != fastPanGuardWasActive {
                            fastPanGuardWasActive = fastPanBypass
                            mailbox.mutate(generation) { $0.fastPanGuardActive = fastPanBypass }
                        }
                    } else {
                        fastPanBypass = fastPanGuard.isActive
                    }
                    let deferredRecipe: HybridPreviewRecipe?
                    let pixel: CVReadOnlyPixelBuffer
                    if fastPanBypass {
                        deferredRecipe = nil
                        pixel = phases[nextIndex] <= 0.5 ? previous.pixelBuffer : current.pixelBuffer
                        mailbox.mutate(generation) { $0.fastPanGuardFrames += 1 }
                    } else {
                        if useFastFlowScale {
                            let didPreSwitch = preSwitchedFastFlowScale && nextIndex == 0
                            mailbox.mutate(generation) {
                                $0.adaptiveFlowScaleFrames += 1
                                if didPreSwitch { $0.adaptiveFlowScalePreSwitches += 1 }
                            }
                        }
                        if usesDeferredCompose {
                            deferredRecipe = hybrid.makePreviewRecipe(
                                previous: previous, current: current, previousLow: activePreviousLow,
                                currentLow: activeCurrentLow, midpoint: next.frame, phase: phases[nextIndex],
                                motionField: resolvedMotion, lowSize: activeLowSize,
                                selectPreviousLow: useFastFlowScale ? previousLow1080 : nil,
                                selectCurrentLow: useFastFlowScale ? currentLow1080 : nil,
                                selectLowSize: useFastFlowScale ? hybrid.low : nil)
                        } else {
                            deferredRecipe = nil
                        }
                        if deferredRecipe != nil {
                            pixel =
                                HybridInterpolator.deferredFallbackMidpointEnabled
                                ? next.frame : previous.pixelBuffer
                        } else {
                            pixel = try hybrid.compose(
                                previous: previous, current: current, previousLow: activePreviousLow,
                                currentLow: activeCurrentLow, midpoint: next.frame, phase: phases[nextIndex],
                                motionField: resolvedMotion,
                                stabilizesSpatialDetail: HybridInterpolator.spatialMovingDetailEnabled
                                    && plan.spatial && multiplier == 2 && plan.input == InputPreset.qhd1440.size,
                                lowSize: activeLowSize,
                                selectPreviousLow: useFastFlowScale ? previousLow1080 : nil,
                                selectCurrentLow: useFastFlowScale ? currentLow1080 : nil,
                                selectLowSize: useFastFlowScale ? hybrid.low : nil)
                        }
                    }
                    let composed = mediaHostTime()
                    let generated = VideoFrame(
                        pixelBuffer: pixel, presentationTime: next.timeStamp,
                        duration: outputDuration, sequence: current.sequence, arrivalTime: current.arrivalTime,
                        windowStamp: current.windowStamp)
                    var packetFrame = packet(generated, original: previous, generated: true, plan: plan)
                    packetFrame.hybridRecipe = deferredRecipe
                    packetFrame.opticalFlowTiming = OpticalFlowTiming(
                        conversion: nil, downscale: nextIndex == 0 ? downscaled - started : 0,
                        forward: hybridTiming.vtReady, backward: hybridTiming.motionWait,
                        reconstruction: composed - interpolated, hybrid: hybridTiming)
                    emit(packetFrame)
                    nextIndex += 1
                }
            }
            guard nextIndex == destinations.count else {
                throw PipelineError(
                    AppText("混合插帧未返回预期数量的生成帧", "Hybrid interpolation returned an unexpected number of frames."))
            }
        } catch {
            let canFallback =
                settings.source == .window && multiplier == 2 && nextIndex == 0
                && !(error is CancellationError)
            if canFallback || (!boundedMotionWaitEnabled && !awaitedMotion) { _ = await motionHandle?.value }
            if canFallback { return false }
            throw error
        }
        if !boundedMotionWaitEnabled && !awaitedMotion { _ = await motionHandle?.value }
        return true
    }

    static func shouldPassthroughHighRefresh(
        deltaSeconds: Double, schedulingSeconds: Double?, transportSeconds: Double,
        multiplier: Int, inputSize: VideoSize, source: InputSource, contentMode: ContentMode,
        hybridQuality: HybridQuality,
        dynamicCadenceCap: Bool = ContentCadence.dynamicCadenceCapEnabled,
        interactiveSixtyGuard: Bool = ContentCadence.interactiveSixtyGuardEnabled,
        allow120HzCapture: Bool = CaptureCatalog.allow120HzCaptureEnabled,
        sixtyToOneTwentyOnSixtyHz: Bool = FrameProcessor.sixtyToOneTwentyOnSixtyHzEnabled
    ) -> Bool {
        guard multiplier > 1, source != .window else { return false }
        let effectiveDelta = min(deltaSeconds, schedulingSeconds ?? deltaSeconds)
        if allow120HzCapture && ContentCadence.isOneTwentyHzTransport(transportSeconds) {
            // Inside a 120 Hz container, never interpolate above 120 fps:
            // - 120 fps (1 tick): always 1× passthrough
            // - 60 fps (2 ticks): 2× runs 60→120; 3×/4× take 1× passthrough
            // - 40 fps (3 ticks): 3× runs 40→120; 4× takes 1× passthrough
            if effectiveDelta < transportSeconds * 1.45 { return true }
            let projectedFPS = Double(multiplier) / max(0.001, effectiveDelta)
            return projectedFPS > 125.0
        }
        if allow120HzCapture && multiplier == 3 && ContentCadence.isSixtyHzTransport(transportSeconds) {
            return effectiveDelta < 1.0 / 45.0
        }
        guard dynamicCadenceCap, multiplier == 2,
            contentMode == .automatic || interactiveSixtyGuard
        else { return false }
        guard ContentCadence.isSixtyHzTransport(transportSeconds) else { return false }
        let isSixtyFPSContent =
            deltaSeconds < transportSeconds * 1.45
            || (schedulingSeconds.map { $0 < transportSeconds * 1.45 } ?? false)
        guard isSixtyFPSContent else { return false }
        // Optional 60→120 (2×) on 60 Hz capture formats when explicitly opted in on fast720 or <= 1080p.
        if allow120HzCapture && sixtyToOneTwentyOnSixtyHz
            && (hybridQuality == .fast720 || inputSize.pixels <= InputPreset.hd1080.size.pixels)
        {
            return false
        }
        return true
    }

    private func shouldPassthroughHarmonicSixty(
        delta: CMTime, schedulingInterval: CMTime?, transportDuration: CMTime, plan: ProcessingPlan
    ) -> Bool {
        Self.shouldPassthroughHighRefresh(
            deltaSeconds: delta.seconds, schedulingSeconds: schedulingInterval?.seconds,
            transportSeconds: transportDuration.seconds, multiplier: plan.multiplier,
            inputSize: plan.input, source: settings.source, contentMode: settings.contentMode,
            hybridQuality: settings.hybridQuality, dynamicCadenceCap: dynamicCadenceCapEnabled,
            interactiveSixtyGuard: interactiveSixtyGuardEnabled, allow120HzCapture: allow120HzCapture)
    }

    private func emitPassthrough(
        _ frame: VideoFrame, duration: CMTime, anchor: Double, plan: ProcessingPlan,
        countAsPassthrough: Bool = true, activatePassthrough: Bool = true,
        emit: @escaping @Sendable (PresentationFrame) -> Void
    ) {
        var video = frame.timed(at: frame.presentationTime, duration: duration)
        video.contentRect = frame.contentRect
        let ready = mediaHostTime()
        let audioDelayFloor =
            settings.source == .captureCard && settings.audioEnabled
            ? settings.presentationMode.audioVideoDelayFloor(multiplier: plan.multiplier) : 0
        var timing = presentation.passthroughFrame(
            sequence: frame.sequence, pts: video.presentationTime.seconds, anchor: anchor,
            outputInterval: duration.seconds, bufferedFrames: settings.presentationMode.bufferedFrames,
            now: ready, activatePassthrough: activatePassthrough, compactColdDelay: interactiveSixtyGuardEnabled,
            minimumDelayFloor: audioDelayFloor)
        if settings.source == .captureCard, settings.audioEnabled {
            timing = timing.allowingAudioPlayback(pts: video.presentationTime.seconds, mode: settings.presentationMode)
        }
        if countAsPassthrough {
            mailbox.mutate(generation) {
                $0.passthroughFrames += 1
                $0.activeEffectiveMultiplier = 1
            }
        }
        emit(
            PresentationFrame(
                generation: generation, video: video, original: frame, generated: false,
                outputSize: plan.output, spatial: plan.spatial, presentationDelay: timing.pair.delay,
                displayIntervalHint: nil, readyTime: ready, timing: timing))
    }

    static func learnsCaptureBursts(settings: SessionDraft, multiplier: Int) -> Bool {
        settings.source == .captureCard && settings.presentationMode == .responsive && multiplier == 2
    }

    private func beginPair(_ frame: VideoFrame, anchor: Double, interval: Double, plan: ProcessingPlan) {
        let learnsCaptureBursts = Self.learnsCaptureBursts(settings: settings, multiplier: plan.multiplier)
        let now = mediaHostTime()
        let presentationMiss =
            (presentation.usesDecoupledPlayoutBound && learnsCaptureBursts)
            ? mailbox.latestTargetPresentationMiss(for: generation) : nil
        activePair = presentation.beginPair(
            sequence: frame.sequence, pts: frame.presentationTime.seconds, anchor: anchor,
            interval: interval, multiplier: plan.multiplier,
            bufferedFrames: settings.presentationMode.bufferedFrames, now: now,
            learnsCaptureBursts: learnsCaptureBursts,
            targetPresentationMissCount: presentationMiss?.count ?? 0,
            lastTargetPresentationMissAt: presentationMiss?.at ?? 0)
        let effectiveMultiplier = (activePair?.evaluate == false || activePair?.probe == true) ? 1 : plan.multiplier
        mailbox.mutate(generation) {
            if $0.activeEffectiveMultiplier != effectiveMultiplier {
                $0.activeEffectiveMultiplier = effectiveMultiplier
            }
        }
    }

    private func packet(
        _ video: VideoFrame, original: VideoFrame, generated: Bool, plan: ProcessingPlan,
        displayIntervalOverride: Double? = nil
    ) -> PresentationFrame {
        var video = video
        video.contentRect = original.contentRect
        let displayInterval: Double?
        if let displayIntervalOverride {
            displayInterval = displayIntervalOverride
        } else if settings.source == .window {
            let fixedInterval = settings.windowSampling.duration.map { $0.seconds / Double(plan.multiplier) }
            displayInterval = fixedInterval ?? (usesStableWindowCadence ? activePair?.outputInterval : nil)
        } else {
            displayInterval = nil
        }
        let ready = mediaHostTime()
        var timing: LiveFrameTiming?
        if var pair = activePair {
            timing = pair.frame(
                pts: video.presentationTime.seconds, ready: ready,
                bufferedFrames: settings.presentationMode.bufferedFrames)
            activePair = pair
        } else {
            let interval = max(0.001, video.duration.seconds * Double(plan.multiplier))
            let pair = LivePairTiming(
                sequence: video.sequence, sourcePTS: video.presentationTime.seconds, anchor: video.arrivalTime,
                interval: interval, multiplier: plan.multiplier, probe: false, evaluate: false,
                bootstrap: false, delay: 0)
            timing = LiveFrameTiming(
                pair: pair, deadline: ready, requiredDelay: ready - video.arrivalTime,
                queuePolicy: plan.multiplier == 1 ? .latest : .ordered)
        }
        if settings.source == .captureCard, settings.audioEnabled {
            timing = timing?.allowingAudioPlayback(pts: video.presentationTime.seconds, mode: settings.presentationMode)
        }
        return PresentationFrame(
            generation: generation, video: video, original: original,
            generated: generated, outputSize: plan.output, spatial: plan.spatial,
            presentationDelay: timing.map { $0.immediate ? 0 : $0.pair.delay } ?? 0,
            displayIntervalHint: displayInterval, readyTime: ready, timing: timing)
    }
    private func prepareVTSource(_ frame: VideoFrame, pool: PixelBufferPool) throws -> VideoFrame {
        if zeroCopyVTInputEnabled, canReuseVTSource(frame, pool: pool) {
            return frame
        }
        return try converter.convert(frame, pool: pool, preserveHDR10: preservesFlowHDR10)
    }

    private func canReuseVTSource(_ frame: VideoFrame, pool: PixelBufferPool) -> Bool {
        guard frame.size == pool.size else { return false }
        let alignment = max(1, sourceRowAlignment)
        return frame.pixelBuffer.withUnsafeBuffer { pixel in
            guard CVPixelBufferGetIOSurface(pixel) != nil,
                CVPixelBufferGetPixelFormatType(pixel) == pool.format,
                CVPixelBufferGetWidth(pixel) == pool.size.width,
                CVPixelBufferGetHeight(pixel) == pool.size.height
            else { return false }
            let isHDR10 = PixelConverter.isHDR10PQ(pixel)
            if isHDR10 && !preservesFlowHDR10 { return false }
            if pool.format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                guard CVPixelBufferGetPlaneCount(pixel) == 2,
                    CVPixelBufferGetWidthOfPlane(pixel, 0) == pool.size.width,
                    CVPixelBufferGetHeightOfPlane(pixel, 0) == pool.size.height,
                    CVPixelBufferGetWidthOfPlane(pixel, 1) == pool.size.width / 2,
                    CVPixelBufferGetHeightOfPlane(pixel, 1) == pool.size.height / 2,
                    CVPixelBufferGetBytesPerRowOfPlane(pixel, 0).isMultiple(of: alignment),
                    CVPixelBufferGetBytesPerRowOfPlane(pixel, 1).isMultiple(of: alignment)
                else { return false }
                if isHDR10 { return true }
                guard let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil),
                    CFEqual(colorSpace, PixelConverter.rec709),
                    (CVBufferCopyAttachment(pixel, kCVImageBufferYCbCrMatrixKey, nil) as? String)
                        == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
                else { return false }
                return true
            }
            guard pool.format == kCVPixelFormatType_32BGRA,
                CVPixelBufferGetBytesPerRow(pixel).isMultiple(of: alignment)
            else { return false }
            if isHDR10 { return true }
            if let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil),
                CFEqual(colorSpace, PixelConverter.rec709)
            {
                return true
            }
            return false
        }
    }

    private func vtFrame(_ frame: VideoFrame) throws -> VTFrameProcessorFrame {
        var output: VTFrameProcessorFrame?
        frame.pixelBuffer.withUnsafeBuffer {
            output = VTFrameProcessorFrame(buffer: $0, presentationTimeStamp: frame.presentationTime)
        }
        guard let output else {
            throw PipelineError(AppText("处理器无法包装输入缓冲", "The frame processor could not wrap the input buffer."))
        }
        return output
    }

    func reconfigure(to next: SessionDraft) async {
        guard next != settings else { return }
        resetting = true
        if let inFlight { _ = try? await inFlight.value }
        inFlight = nil
        let onlyPresentationOrDisplayPolicy =
            settings.contentMode == next.contentMode && settings.interpolation == next.interpolation
            && settings.backend == next.backend && settings.hybridQuality == next.hybridQuality
            && settings.upscaling == next.upscaling && settings.outputPreset == next.outputPreset
        let spatialOrOutputChanged =
            settings.upscaling != next.upscaling || settings.outputPreset != next.outputPreset
        let onlySpatialOrPresentationPolicy =
            spatialHotToggleEnabled
            && settings.contentMode == next.contentMode && settings.interpolation == next.interpolation
            && settings.backend == next.backend && settings.hybridQuality == next.hybridQuality
        let presentationModeChanged = settings.presentationMode != next.presentationMode
        settings = next
        usesStableWindowCadence = next.usesStableWindowCadence
        if !isFastPanGuardEnabled {
            fastPanGuard.reset()
            adaptiveFlowScale.reset()
            fastPanPreSwitch.reset()
            if fastPanGuardWasActive {
                fastPanGuardWasActive = false
                mailbox.mutate(generation) { $0.fastPanGuardActive = false }
            }
        }
        let referencePQOverride: Bool? = next.hdrDisplayStyle == .reference ? true : nil
        hybrid?.hdr10ReferencePQOverride = referencePQOverride
        flowInterpolator?.hdr10ReferencePQOverride = referencePQOverride
        if onlyPresentationOrDisplayPolicy {
            if presentationModeChanged {
                presentation.resetTiming(retainingReadinessAt: nil)
                mailbox.mutate(generation) { $0.phaseSamples = presentation.sampleCount }
            }
            resetting = false
            return
        }
        if onlySpatialOrPresentationPolicy, spatialOrOutputChanged, let currentPlan = plan,
            let updatedPlan = try? ProcessingPlan.make(size: currentPlan.input, settings: next),
            updatedPlan.backend == currentPlan.backend,
            updatedPlan.multiplier == currentPlan.multiplier
        {
            plan = updatedPlan
            if presentationModeChanged {
                presentation.resetTiming(retainingReadinessAt: nil)
                mailbox.mutate(generation) { $0.phaseSamples = presentation.sampleCount }
            }
            if hybrid == nil && flowInterpolator == nil {
                mailbox.mutate(generation) { $0.backend = updatedPlan.title }
            }
            resetting = false
            return
        }
        processor?.endSession()
        processor = nil
        flowInterpolator = nil
        hybrid = nil
        previous = nil
        plan = nil
        submittedPair = false
        presentation = LivePresentationController()
        activePair = nil
        fastPanGuard.reset()
        fastPanGuardWasActive = false
        adaptiveFlowScale.reset()
        fastPanPreSwitch.reset()
        sourcePool = nil
        sourceRowAlignment = 1
        destinationPool = nil
        readOnlyOutputPool = nil
        resetting = false
    }

    func reset() async {
        resetting = true
        if let inFlight { _ = try? await inFlight.value }
        inFlight = nil
        processor?.endSession()
        processor = nil
        flowInterpolator = nil
        hybrid = nil
        previous = nil
        plan = nil
        presentation = LivePresentationController()
        activePair = nil
        fastPanGuard.reset()
        fastPanGuardWasActive = false
        adaptiveFlowScale.reset()
        fastPanPreSwitch.reset()
        sourcePool = nil
        sourceRowAlignment = 1
        destinationPool = nil
        readOnlyOutputPool = nil
        resetting = false
    }
}
