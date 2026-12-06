import CoreImage
import CoreVideo
import Foundation
import Metal
import Vision

struct HybridDownscaleTiming: Sendable, Equatable {
    let cacheHits: Int
    let cacheMisses: Int
    /// Caller-thread wall-clock time spent in Metal `commit() + waitUntilCompleted()` during low-res downscale.
    let gpuWait: Double
    /// Metal GPU kernel execution time (`gpuEndTime - gpuStartTime`) for low-res downscale.
    let gpuExecution: Double
    /// CPU 2:1 SIMD shrink duration when used.
    let cpuDuration: Double
}

struct HybridReadinessTiming: Sendable, Equatable {
    /// Time from VT submission to VT midpoint availability.
    let vtReady: Double
    /// Backward media-engine motion estimation duration (B -> A), overlapping with VT.
    let backwardMotion: Double?
    /// Forward media-engine motion estimation duration (A -> B), following backward ME.
    let forwardMotion: Double?
    /// Extra wall-clock wait strictly after VT midpoint was ready while waiting for ME completion.
    let motionWait: Double
    /// Non-overlapping critical-path time from VT submission to midpoint+motion availability.
    let criticalPath: Double
    /// Breakdown of low-res reference preparation (cache hits, CPU vs GPU shrink wait & execution).
    let downscaleDetail: HybridDownscaleTiming?

    static func compute(
        submittedAt: Double,
        vtReadyAt: Double,
        motionStartedAt: Double?,
        backwardFinishedAt: Double?,
        forwardFinishedAt: Double?,
        afterMotionWaitAt: Double,
        timedOut: Bool = false,
        downscaleDetail: HybridDownscaleTiming? = nil
    ) -> HybridReadinessTiming {
        let vtReady = max(0, vtReadyAt - submittedAt)
        let backward: Double? =
            if let motionStartedAt, let backwardFinishedAt {
                max(0, backwardFinishedAt - motionStartedAt)
            } else {
                nil
            }
        let forward: Double? =
            if let backwardFinishedAt, let forwardFinishedAt {
                max(0, forwardFinishedAt - backwardFinishedAt)
            } else {
                nil
            }
        let motionFinished = timedOut ? nil : (forwardFinishedAt ?? backwardFinishedAt)
        let motionWait: Double
        if let motionFinished {
            motionWait = max(0, motionFinished - vtReadyAt)
        } else {
            motionWait = max(0, afterMotionWaitAt - vtReadyAt)
        }
        let readyAt = max(vtReadyAt, motionFinished ?? afterMotionWaitAt)
        let criticalPath = max(0, readyAt - submittedAt)
        return HybridReadinessTiming(
            vtReady: vtReady,
            backwardMotion: backward,
            forwardMotion: forward,
            motionWait: motionWait,
            criticalPath: criticalPath,
            downscaleDetail: downscaleDetail)
    }
}

struct OpticalFlowTiming: Sendable {
    let conversion: Double?
    let downscale: Double
    let forward: Double
    let backward: Double
    let reconstruction: Double
    let hybrid: HybridReadinessTiming?

    init(
        conversion: Double?,
        downscale: Double,
        forward: Double,
        backward: Double,
        reconstruction: Double,
        hybrid: HybridReadinessTiming? = nil
    ) {
        self.conversion = conversion
        self.downscale = downscale
        self.forward = forward
        self.backward = backward
        self.reconstruction = reconstruction
        self.hybrid = hybrid
    }
}

/// Confined to FrameProcessor's actor. Native Vision buffers never leave this executor.
final class FlowInterpolator {
    let input: VideoSize
    let work: VideoSize
    let loadedFromPrecompiledMetallib: Bool
    private(set) var timing: OpticalFlowTiming?
    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let pipeline: any MTLComputePipelineState
    private let nv12Pipeline: (any MTLComputePipelineState)?
    private let downscalePipeline: any MTLComputePipelineState
    private let downscaleNV12Pipeline: (any MTLComputePipelineState)?
    /// Summed forward and backward motion, in motion-image pixels, below which a pixel that is identical in
    /// both sources keeps its source value instead of a resampled one, so static fine detail does not
    /// alternate between sharp sources and softer midpoints. A higher limit can erase thin moving details.
    static let defaultStaticFlowLimit: Float = 4
    /// Preserve HDR10 PQ pixel encoding and BT.2020/ST.2084 attachments across explicit optical-flow and
    /// VideoToolbox FRC backends so generated frames match original frame luminance and color
    /// (`PLAYGLIDE_FLOW_HDR_PASSTHROUGH=0` opts out for A/B rollback).
    static let hdrPassthroughEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_FLOW_HDR_PASSTHROUGH"] != "0"
    /// Use full 4×4 bilinear coverage when downscaling >4:1 (e.g. 4K→270p) and align NV12 static-lock
    /// threshold to 0.014 (> 1-LSB NV12 luma step `sqrt(3)/219 = 0.00791`)
    /// (`PLAYGLIDE_FLOW_ANTIALIAS_DOWNSCALE=0` restores legacy 2×2 taps and 0.006 threshold for A/B rollback).
    static let antialiasDownscaleEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_FLOW_ANTIALIAS_DOWNSCALE"] != "0"
    private let staticFlowLimit: Float
    private let preservesHDR10: Bool
    var hdr10ReferencePQOverride: Bool?
    var antialiasDownscaleOverride: Bool?
    private let cache: CVMetalTextureCache
    private var textureCacheFlushCounter = 0
    private let forwardTexture: any MTLTexture
    private let backwardTexture: any MTLTexture
    private let lowPool: PixelBufferPool
    private let outputPool: PixelBufferPool
    private let converter = PixelConverter()
    private var conversionPool: PixelBufferPool?
    private let preferFlowTextureViews: Bool
    private(set) var flowTextureViewHits = 0
    private(set) var flowTextureUploadFallbacks = 0
    private var cachedLow: (source: CVReadOnlyPixelBuffer, pixel: CVReadOnlyPixelBuffer)?
    private var cachedConversion: (source: CVReadOnlyPixelBuffer, frame: VideoFrame)?

    private struct Reference {
        let frame: VideoFrame
        let image: CVMetalTexture
        let chroma: CVMetalTexture?
        /// Normalized offset from chroma texel centers to the sample positions of this surface's siting.
        var chromaOffset = SIMD2<Float>(0, 0)
        var isHDR10PQ = false
    }

    private struct FlowField {
        let texture: any MTLTexture
        let view: CVMetalTexture?
        let pixel: CVPixelBuffer?
    }

    init(
        size: VideoSize, preferFlowTextureViews: Bool = true, preferNV12: Bool = true,
        prefersOcclusionSelection: Bool = ProcessInfo.processInfo.environment["PLAYGLIDE_FLOW_OCCLUSION_SELECT"] == "1",
        staticFlowLimit: Float = Float(ProcessInfo.processInfo.environment["PLAYGLIDE_FLOW_STATIC_LIMIT"] ?? "")
            ?? FlowInterpolator.defaultStaticFlowLimit,
        preservesHDR10: Bool = FlowInterpolator.hdrPassthroughEnabled
    ) throws {
        input = size
        self.preferFlowTextureViews = preferFlowTextureViews
        self.staticFlowLimit = max(0, staticFlowLimit)
        self.preservesHDR10 = preservesHDR10
        let scale = min(1, 480.0 / Double(max(size.width, size.height)))
        let work = VideoSize(
            width: max(32, Int((Double(size.width) * scale / 2).rounded()) * 2),
            height: max(32, Int((Double(size.height) * scale / 2).rounded()) * 2))
        self.work = work
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw PipelineError(AppText("光流重建需要可用的Metal设备", "Optical flow reconstruction requires a Metal device."))
        }
        self.device = device
        self.queue = queue
        let loaded = try MetalLibraryLoader.loadLibrary(
            device: device,
            requiredFunctions: ["downscale", "interpolate"],
            shaderFile: "FlowShaders.metal")
        let library = loaded.library
        loadedFromPrecompiledMetallib = loaded.precompiled
        func makePipeline(name: String, nv12: Bool) throws -> any MTLComputePipelineState {
            let constants = MTLFunctionConstantValues()
            var nv12 = nv12
            constants.setConstantValue(&nv12, type: .bool, index: 0)
            if name == "interpolate" {
                var selectsOcclusion = prefersOcclusionSelection
                constants.setConstantValue(&selectsOcclusion, type: .bool, index: 1)
            }
            let function = try library.makeFunction(name: name, constantValues: constants)
            return try device.makeComputePipelineState(function: function)
        }
        pipeline = try makePipeline(name: "interpolate", nv12: false)
        nv12Pipeline = preferNV12 ? try makePipeline(name: "interpolate", nv12: true) : nil
        downscalePipeline = try makePipeline(name: "downscale", nv12: false)
        downscaleNV12Pipeline = preferNV12 ? try makePipeline(name: "downscale", nv12: true) : nil
        var cache: CVMetalTextureCache?
        let cacheAttributes = [kCVMetalTextureCacheMaximumTextureAgeKey as String: 1.0] as CFDictionary
        guard CVMetalTextureCacheCreate(nil, cacheAttributes, device, nil, &cache) == kCVReturnSuccess, let cache else {
            throw PipelineError(AppText("无法创建光流纹理缓存", "Could not create the optical flow texture cache."))
        }
        self.cache = cache
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rg16Float, width: work.width,
            height: work.height, mipmapped: false)
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let forward = device.makeTexture(descriptor: descriptor),
            let backward = device.makeTexture(descriptor: descriptor)
        else {
            throw PipelineError(AppText("无法分配双向光流纹理", "Could not allocate bidirectional optical flow textures."))
        }
        forwardTexture = forward
        backwardTexture = backward
        lowPool = try PixelBufferPool(
            size: work, format: kCVPixelFormatType_32BGRA, allocationThreshold: 8, minimumBufferCount: 3)
        outputPool = try PixelBufferPool(size: size, format: kCVPixelFormatType_32BGRA)
    }

    func reset() {
        cachedLow = nil
        cachedConversion = nil
        timing = nil
        CVMetalTextureCacheFlush(cache, 0)
    }

    func interpolate(previous: VideoFrame, current: VideoFrame, phase: Float = 0.5) throws -> CVReadOnlyPixelBuffer {
        try autoreleasepool { try interpolateFrame(previous: previous, current: current, phase: phase) }
    }

    private func interpolateFrame(previous: VideoFrame, current: VideoFrame, phase: Float) throws
        -> CVReadOnlyPixelBuffer
    {
        guard previous.size == input, current.size == input, phase > 0, phase < 1 else {
            throw PipelineError(AppText("光流参考尺寸或相位无效", "Invalid optical flow reference size or phase."))
        }
        let first: Reference
        let second: Reference
        let reconstructionPipeline: any MTLComputePipelineState
        var conversion: Double?
        if let nv12Pipeline, let a = nv12Reference(previous), let b = nv12Reference(current) {
            first = a
            second = b
            reconstructionPipeline = nv12Pipeline
            cachedConversion = nil
        } else {
            let a = try bgraFrame(previous, conversion: &conversion)
            let b = try bgraFrame(current, conversion: &conversion)
            cachedConversion = b.pixelBuffer === current.pixelBuffer ? nil : (current.pixelBuffer, b)
            first = try bgraReference(a)
            second = try bgraReference(b)
            reconstructionPipeline = pipeline
        }
        let started = mediaHostTime()
        let lowA: CVReadOnlyPixelBuffer
        let lowB: CVReadOnlyPixelBuffer
        if let cachedLow, cachedLow.source === first.frame.pixelBuffer {
            lowA = cachedLow.pixel
            lowB = try reduced(second)
        } else {
            (lowA, lowB) = try reducedPair(first, second)
        }
        cachedLow = (second.frame.pixelBuffer, lowB)
        // Release each request after perform; keep its returned field alive through synthesis.
        let downscaled = mediaHostTime()
        let forward = try flowField(estimate(from: lowA, to: lowB), fallback: forwardTexture)
        let forwardEstimated = mediaHostTime()
        let backward = try flowField(estimate(from: lowB, to: lowA), fallback: backwardTexture)
        let forwardSeconds = forwardEstimated - downscaled
        let backwardSeconds = mediaHostTime() - forwardEstimated
        let estimated = mediaHostTime()
        let isHDR10Output = preservesHDR10 && first.isHDR10PQ && second.isHDR10PQ
        let isSourceSRGB =
            !isHDR10Output && first.chroma == nil
            && first.frame.pixelBuffer.withUnsafeBuffer { PixelConverter.isSRGB($0) }
        let antialiasDownscale = antialiasDownscaleOverride ?? Self.antialiasDownscaleEnabled
        let hdrBits: UInt32 =
            isHDR10Output
            ? UInt32(
                PreviewImageRenderer.hdr10ShaderModeBits(
                    referencePQ: hdr10ReferencePQOverride ?? PreviewImageRenderer.hdr10ReferencePQEnabled))
            : 0
        var hdrMode: UInt32 = hdrBits | (antialiasDownscale ? 8 : 0)
        let output = try outputPool.makeMutable()
        try output.withUnsafeBuffer { outputRaw in
            if isHDR10Output {
                PixelConverter.attachHDR10PQ(to: outputRaw)
            } else if isSourceSRGB {
                PixelConverter.attachSRGB(to: outputRaw)
            } else {
                PixelConverter.attach709(to: outputRaw)
            }
            let resultTexture = try texture(outputRaw, format: .bgra8Unorm, size: input, usage: .shaderWrite)
            guard let a = CVMetalTextureGetTexture(first.image),
                let b = CVMetalTextureGetTexture(second.image),
                let result = CVMetalTextureGetTexture(resultTexture),
                let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder()
            else {
                throw PipelineError(
                    AppText("无法编码原尺寸光流重建", "Could not encode native-resolution optical flow reconstruction."))
            }
            encoder.setComputePipelineState(reconstructionPipeline)
            encoder.setTexture(a, index: 0)
            encoder.setTexture(b, index: 1)
            encoder.setTexture(forward.texture, index: 2)
            encoder.setTexture(backward.texture, index: 3)
            encoder.setTexture(result, index: 4)
            if let aChroma = first.chroma, let bChroma = second.chroma {
                encoder.setTexture(CVMetalTextureGetTexture(aChroma), index: 5)
                encoder.setTexture(CVMetalTextureGetTexture(bChroma), index: 6)
            }
            var parameters = SIMD4<Float>(phase, Float(work.width), Float(work.height), staticFlowLimit)
            encoder.setBytes(&parameters, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            var chromaOffsets = SIMD4<Float>(
                first.chromaOffset.x, first.chromaOffset.y, second.chromaOffset.x, second.chromaOffset.y)
            encoder.setBytes(&chromaOffsets, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
            encoder.setBytes(&hdrMode, length: MemoryLayout<UInt32>.stride, index: 2)
            encoder.dispatchThreads(
                MTLSize(width: input.width, height: input.height, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            encoder.endEncoding()
            // Keep the source buffers and texture views alive through GPU completion.
            withExtendedLifetime((first, second, resultTexture, forward, backward)) {
                command.commit()
                command.waitUntilCompleted()
            }
            flushTextureCacheIfDue()
            if let error = command.error { throw error }
            guard command.status == .completed else {
                throw PipelineError(AppText("光流GPU重建没有完成", "GPU optical flow reconstruction did not complete."))
            }
        }
        let pixel = CVReadOnlyPixelBuffer(output)
        timing = OpticalFlowTiming(
            conversion: conversion, downscale: downscaled - started, forward: forwardSeconds,
            backward: backwardSeconds, reconstruction: mediaHostTime() - estimated)
        return pixel
    }

    private func flushTextureCacheIfDue() {
        guard PreviewImageRenderer.periodicTextureCacheFlushEnabled else { return }
        textureCacheFlushCounter &+= 1
        if textureCacheFlushCounter >= 60 {
            textureCacheFlushCounter = 0
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    private func flowField(_ pixel: CVPixelBuffer, fallback: any MTLTexture) throws -> FlowField {
        guard CVPixelBufferGetWidth(pixel) == work.width, CVPixelBufferGetHeight(pixel) == work.height,
            CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half
        else { throw PipelineError(AppText("光流像素格式或尺寸不一致", "Optical flow pixel formats or dimensions do not match.")) }
        if preferFlowTextureViews, CVPixelBufferGetIOSurface(pixel) != nil {
            var view: CVMetalTexture?
            let attributes = [kCVMetalTextureUsage as String: MTLTextureUsage.shaderRead.rawValue] as CFDictionary
            let status = CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixel, attributes, .rg16Float, work.width, work.height, 0, &view)
            if status == kCVReturnSuccess, let view, let texture = CVMetalTextureGetTexture(view) {
                flowTextureViewHits += 1
                // Vision results and their views remain actor-owned until synthesis completes.
                return FlowField(texture: texture, view: view, pixel: pixel)
            }
        }
        try upload(pixel, to: fallback)
        flowTextureUploadFallbacks += 1
        return FlowField(texture: fallback, view: nil, pixel: nil)
    }

    private func reduced(_ reference: Reference) throws -> CVReadOnlyPixelBuffer {
        guard let command = queue.makeCommandBuffer() else {
            throw PipelineError(AppText("无法编码光流缩图", "Could not encode optical flow downscaling."))
        }
        let output = try lowPool.makeMutable()
        try output.withUnsafeBuffer { raw in
            let destinationView = try encodeDownscale(reference, into: raw, command: command)
            withExtendedLifetime((reference, destinationView)) {
                command.commit()
                command.waitUntilCompleted()
            }
        }
        if let error = command.error { throw error }
        guard command.status == .completed else {
            throw PipelineError(AppText("光流缩图没有完成", "Optical flow downscaling did not complete."))
        }
        return CVReadOnlyPixelBuffer(output)
    }

    private func reducedPair(_ first: Reference, _ second: Reference) throws -> (
        CVReadOnlyPixelBuffer, CVReadOnlyPixelBuffer
    ) {
        guard let command = queue.makeCommandBuffer() else {
            throw PipelineError(AppText("无法编码光流缩图", "Could not encode optical flow downscaling."))
        }
        let firstOutput = try lowPool.makeMutable()
        let secondOutput = try lowPool.makeMutable()
        try firstOutput.withUnsafeBuffer { firstRaw in
            try secondOutput.withUnsafeBuffer { secondRaw in
                let firstView: CVMetalTexture
                let secondView: CVMetalTexture
                if HybridInterpolator.concurrentShrinkEncoderEnabled {
                    guard let encoder = command.makeComputeCommandEncoder(dispatchType: .concurrent) else {
                        throw PipelineError(AppText("无法编码光流缩图", "Could not encode optical flow downscaling."))
                    }
                    firstView = try encodeDownscale(first, into: firstRaw, encoder: encoder)
                    secondView = try encodeDownscale(second, into: secondRaw, encoder: encoder)
                    encoder.endEncoding()
                } else {
                    firstView = try encodeDownscale(first, into: firstRaw, command: command)
                    secondView = try encodeDownscale(second, into: secondRaw, command: command)
                }
                withExtendedLifetime((first, second, firstView, secondView)) {
                    command.commit()
                    command.waitUntilCompleted()
                }
            }
        }
        if let error = command.error { throw error }
        guard command.status == .completed else {
            throw PipelineError(AppText("光流缩图没有完成", "Optical flow downscaling did not complete."))
        }
        return (CVReadOnlyPixelBuffer(firstOutput), CVReadOnlyPixelBuffer(secondOutput))
    }

    private func encodeDownscale(
        _ reference: Reference, into raw: CVPixelBuffer, command: any MTLCommandBuffer
    ) throws -> CVMetalTexture {
        guard let encoder = command.makeComputeCommandEncoder() else {
            throw PipelineError(AppText("无法编码光流缩图", "Could not encode optical flow downscaling."))
        }
        let view = try encodeDownscale(reference, into: raw, encoder: encoder)
        encoder.endEncoding()
        return view
    }

    private func encodeDownscale(
        _ reference: Reference, into raw: CVPixelBuffer, encoder: any MTLComputeCommandEncoder
    ) throws -> CVMetalTexture {
        PixelConverter.attach709(to: raw)
        let destinationView = try texture(raw, format: .bgra8Unorm, size: work, usage: .shaderWrite)
        guard let source = CVMetalTextureGetTexture(reference.image),
            let destination = CVMetalTextureGetTexture(destinationView)
        else { throw PipelineError(AppText("无法编码光流缩图", "Could not encode optical flow downscaling.")) }
        if let chroma = reference.chroma, let downscaleNV12Pipeline {
            encoder.setComputePipelineState(downscaleNV12Pipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(destination, index: 1)
            encoder.setTexture(CVMetalTextureGetTexture(chroma), index: 2)
        } else {
            encoder.setComputePipelineState(downscalePipeline)
            encoder.setTexture(source, index: 0)
            encoder.setTexture(destination, index: 1)
        }
        var chromaOffset = reference.chromaOffset
        encoder.setBytes(&chromaOffset, length: MemoryLayout<SIMD2<Float>>.stride, index: 0)
        let antialiasDownscale = antialiasDownscaleOverride ?? Self.antialiasDownscaleEnabled
        let hdrBits: UInt32 =
            preservesHDR10 && reference.isHDR10PQ
            ? UInt32(
                PreviewImageRenderer.hdr10ShaderModeBits(
                    referencePQ: hdr10ReferencePQOverride ?? PreviewImageRenderer.hdr10ReferencePQEnabled))
            : 0
        var hdrMode: UInt32 = hdrBits | (antialiasDownscale ? 8 : 0)
        encoder.setBytes(&hdrMode, length: MemoryLayout<UInt32>.stride, index: 1)
        encoder.dispatchThreads(
            MTLSize(width: work.width, height: work.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        return destinationView
    }
    private func estimate(from: CVReadOnlyPixelBuffer, to: CVReadOnlyPixelBuffer) throws -> CVPixelBuffer {
        var result: CVPixelBuffer?
        try autoreleasepool {
            try from.withUnsafeBuffer { source in
                try to.withUnsafeBuffer { target in
                    let request = VNGenerateOpticalFlowRequest(targetedCVPixelBuffer: target, options: [:])
                    request.revision = VNGenerateOpticalFlowRequestRevision1
                    request.computationAccuracy = .medium
                    request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half
                    try VNImageRequestHandler(cvPixelBuffer: source, options: [:]).perform([request])
                    result = request.results?.first?.pixelBuffer
                }
            }
        }
        guard let result else {
            throw PipelineError(AppText("光流估计没有返回位移场", "Optical flow estimation returned no displacement field."))
        }
        return result
    }
    private func upload(_ pixel: CVPixelBuffer, to texture: any MTLTexture) throws {
        guard CVPixelBufferGetWidth(pixel) == work.width, CVPixelBufferGetHeight(pixel) == work.height,
            CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_TwoComponent16Half,
            CVPixelBufferLockBaseAddress(pixel, .readOnly) == kCVReturnSuccess
        else {
            throw PipelineError(AppText("光流像素格式或尺寸不一致", "Optical flow pixel formats or dimensions do not match."))
        }
        defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixel) else {
            throw PipelineError(AppText("光流数据不可读", "Optical flow data is unreadable."))
        }
        texture.replace(
            region: MTLRegionMake2D(0, 0, work.width, work.height), mipmapLevel: 0, withBytes: base,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixel))
    }
    private func bgraFrame(_ frame: VideoFrame, conversion: inout Double?) throws -> VideoFrame {
        if frame.pixelBuffer.withUnsafeBuffer({ CVPixelBufferGetPixelFormatType($0) }) == kCVPixelFormatType_32BGRA {
            return frame
        }
        if let cachedConversion, cachedConversion.source === frame.pixelBuffer { return cachedConversion.frame }
        let started = mediaHostTime()
        let pool = try conversionPool ?? PixelBufferPool(size: input, format: kCVPixelFormatType_32BGRA)
        conversionPool = pool
        let converted = try converter.convert(frame, pool: pool, preserveHDR10: preservesHDR10)
        conversion = (conversion ?? 0) + (mediaHostTime() - started)
        return converted
    }

    private func bgraReference(_ frame: VideoFrame) throws -> Reference {
        var view: CVMetalTexture?
        var isHDR10 = false
        try frame.pixelBuffer.withUnsafeBuffer { pixel in
            isHDR10 = preservesHDR10 && PixelConverter.isHDR10PQ(pixel)
            view = try texture(pixel, format: .bgra8Unorm, size: input)
        }
        guard let view else {
            throw PipelineError(AppText("无法映射 BGRA 参考图像", "Could not map the BGRA reference image."))
        }
        return Reference(frame: frame, image: view, chroma: nil, isHDR10PQ: isHDR10)
    }

    private func nv12Reference(_ frame: VideoFrame) -> Reference? {
        var reference: Reference?
        frame.pixelBuffer.withUnsafeBuffer { pixel in
            // The shader decodes progressive video-range Rec.709 (or HDR10 PQ BT.2020 when preservesHDR10 is enabled)
            // at center, left, top or bottom 4:2:0 siting. Delegate any other color profile or plane layout to Core Image.
            guard CVPixelBufferGetPixelFormatType(pixel) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                CVPixelBufferGetPlaneCount(pixel) == 2, CVPixelBufferGetIOSurface(pixel) != nil
            else { return }
            let isHDR10 = preservesHDR10 && PixelConverter.isHDR10PQ(pixel)
            let matrix = CVBufferCopyAttachment(pixel, kCVImageBufferYCbCrMatrixKey, nil) as? String
            let validColor: Bool
            if isHDR10 {
                validColor =
                    matrix == nil
                    || matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String
                    || matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            } else if let colorSpace = CVBufferCopyAttachment(pixel, kCVImageBufferCGColorSpaceKey, nil),
                CFEqual(colorSpace, PixelConverter.rec709),
                matrix == kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String
            {
                validColor = true
            } else {
                validColor = false
            }
            guard validColor,
                ((CVBufferCopyAttachment(pixel, kCVImageBufferFieldCountKey, nil) as? NSNumber)?.intValue ?? 1) == 1,
                let siting = PixelConverter.chromaSitingOffset(of: pixel)
            else { return }
            let chroma = VideoSize(width: input.width / 2, height: input.height / 2)
            guard CVPixelBufferGetWidthOfPlane(pixel, 0) == input.width,
                CVPixelBufferGetHeightOfPlane(pixel, 0) == input.height,
                input.width.isMultiple(of: 2), input.height.isMultiple(of: 2),
                CVPixelBufferGetWidthOfPlane(pixel, 1) == chroma.width,
                CVPixelBufferGetHeightOfPlane(pixel, 1) == chroma.height,
                let lumaView = try? texture(pixel, format: .r8Unorm, size: input),
                let chromaView = try? texture(pixel, format: .rg8Unorm, size: chroma, plane: 1)
            else { return }
            reference = Reference(
                frame: frame, image: lumaView, chroma: chromaView,
                chromaOffset: siting / SIMD2(Float(input.width), Float(input.height)), isHDR10PQ: isHDR10)
        }
        return reference
    }

    private func texture(
        _ pixel: CVPixelBuffer, format: MTLPixelFormat, size: VideoSize, plane: Int = 0,
        usage: MTLTextureUsage = .shaderRead
    ) throws -> CVMetalTexture {
        var result: CVMetalTexture?
        let attributes = [kCVMetalTextureUsage as String: usage.rawValue] as CFDictionary
        guard
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pixel, attributes, format,
                size.width, size.height, plane, &result) == kCVReturnSuccess,
            let result, CVMetalTextureGetTexture(result) != nil
        else { throw PipelineError(AppText("无法映射原尺寸图像纹理", "Could not map the native-resolution image texture.")) }
        return result
    }
}
