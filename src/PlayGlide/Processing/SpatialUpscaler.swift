import CoreImage
import Foundation
import Metal
import MetalFX

/// Confined to one renderer/executor; all commands use the caller's serial Metal queue.
final class SpatialUpscaler {
    enum Precision: Equatable, Sendable {
        case unorm8
        case unorm10
        case float16
    }

    /// Selects MetalFX Spatial intermediate texture precision (default 10-bit `.bgr10a2Unorm`/`.rgb10a2Unorm`;
    /// set `PLAYGLIDE_SPATIAL_10BIT=0` for 8-bit `.bgra8Unorm` A/B rollback, or `=fp16` for `.rgba16Float`).
    static let configuredPrecision: Precision = {
        switch ProcessInfo.processInfo.environment["PLAYGLIDE_SPATIAL_10BIT"]?.lowercased() {
        case "0", "false", "8", "8bit":
            return .unorm8
        case "fp16", "16", "float16":
            return .float16
        default:
            return .unorm10
        }
    }()

    /// Keep `MTLFXSpatialScaler` intermediate textures at minimal usage (omitting `.shaderWrite` on the
    /// Direct Metal / deferred hybrid render-target path) to preserve Apple Silicon hardware lossless texture
    /// compression (`PLAYGLIDE_SPATIAL_MINIMAL_USAGE=0` restores legacy `.shaderWrite` flags for A/B rollback).
    static let minimalTextureUsageEnabled =
        ProcessInfo.processInfo.environment["PLAYGLIDE_SPATIAL_MINIMAL_USAGE"] != "0"

    private let device: any MTLDevice
    let precision: Precision
    private let minimalTextureUsage: Bool
    private(set) var activePixelFormat: MTLPixelFormat = .bgra8Unorm
    private var inputRequiresShaderWrite = false
    private var scaler: (any MTLFXSpatialScaler)?
    private var inputTexture: (any MTLTexture)?
    private var outputTexture: (any MTLTexture)?

    init(
        device: any MTLDevice,
        precision: Precision = SpatialUpscaler.configuredPrecision,
        minimalTextureUsage: Bool = SpatialUpscaler.minimalTextureUsageEnabled
    ) {
        self.device = device
        self.precision = precision
        self.minimalTextureUsage = minimalTextureUsage
    }

    func prepare(input: VideoSize, output: VideoSize, requiresShaderWriteInput: Bool = false) throws -> (
        input: any MTLTexture, output: any MTLTexture, scaler: any MTLFXSpatialScaler
    ) {
        try configure(input: input, output: output, requiresShaderWriteInput: requiresShaderWriteInput)
        guard let scaler, let inputTexture, let outputTexture else {
            throw PipelineError(AppText("Spatial 资源不可用", "MetalFX Spatial resources are unavailable."))
        }
        scaler.colorTexture = inputTexture
        scaler.outputTexture = outputTexture
        scaler.inputContentWidth = input.width
        scaler.inputContentHeight = input.height
        return (inputTexture, outputTexture, scaler)
    }

    func encode(
        _ image: CIImage, input: VideoSize, output: VideoSize,
        context: CIContext, command: any MTLCommandBuffer, hdr10PQ: Bool = false
    ) throws -> CIImage {
        let resources = try prepare(input: input, output: output, requiresShaderWriteInput: true)
        let colorSpace = hdr10PQ ? PixelConverter.itur2100PQ : PixelConverter.sRGB
        context.render(
            image, to: resources.input, commandBuffer: command,
            bounds: image.extent, colorSpace: colorSpace)
        resources.scaler.encode(commandBuffer: command)
        guard let result = CIImage(mtlTexture: resources.output, options: [.colorSpace: colorSpace]) else {
            throw PipelineError(AppText("无法读取 Spatial 输出", "Could not read MetalFX Spatial output."))
        }
        return result
    }

    private func configure(input: VideoSize, output: VideoSize, requiresShaderWriteInput: Bool) throws {
        let needsShaderWrite = !minimalTextureUsage || requiresShaderWriteInput
        if inputTexture?.width == input.width, inputTexture?.height == input.height,
            outputTexture?.width == output.width, outputTexture?.height == output.height,
            inputRequiresShaderWrite == needsShaderWrite
        {
            return
        }
        // Release old textures before allocating new ones to avoid a 2× VRAM spike across resolution changes.
        scaler = nil
        inputTexture = nil
        outputTexture = nil
        let candidateFormats: [MTLPixelFormat]
        switch precision {
        case .unorm8:
            candidateFormats = [.bgra8Unorm]
        case .unorm10:
            candidateFormats = [.bgr10a2Unorm, .rgb10a2Unorm, .bgra8Unorm]
        case .float16:
            candidateFormats = [.rgba16Float, .bgr10a2Unorm, .rgb10a2Unorm, .bgra8Unorm]
        }
        for format in candidateFormats {
            let descriptor = MTLFXSpatialScalerDescriptor()
            descriptor.inputWidth = input.width
            descriptor.inputHeight = input.height
            descriptor.outputWidth = output.width
            descriptor.outputHeight = output.height
            descriptor.colorTextureFormat = format
            descriptor.outputTextureFormat = format
            descriptor.colorProcessingMode = .perceptual
            guard let scaler = descriptor.makeSpatialScaler(device: device) else { continue }
            let source = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: input.width,
                height: input.height, mipmapped: false)
            source.storageMode = .private
            let sourceRequiredUsage: MTLTextureUsage =
                needsShaderWrite ? [.renderTarget, .shaderRead, .shaderWrite] : [.renderTarget, .shaderRead]
            source.usage = scaler.colorTextureUsage.union(sourceRequiredUsage)
            let destination = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: format, width: output.width,
                height: output.height, mipmapped: false)
            destination.storageMode = .private
            let destinationRequiredUsage: MTLTextureUsage =
                minimalTextureUsage ? [.shaderRead] : [.renderTarget, .shaderRead, .shaderWrite]
            destination.usage = scaler.outputTextureUsage.union(destinationRequiredUsage)
            guard let sourceTexture = device.makeTexture(descriptor: source),
                let destinationTexture = device.makeTexture(descriptor: destination)
            else {
                throw PipelineError(AppText("MetalFX 纹理分配失败", "Could not allocate MetalFX textures."))
            }
            self.scaler = scaler
            inputTexture = sourceTexture
            outputTexture = destinationTexture
            activePixelFormat = format
            inputRequiresShaderWrite = needsShaderWrite
            return
        }
        throw PipelineError(
            AppText("MetalFX 不接受此输入/输出尺寸", "MetalFX does not support these input and output resolutions."))
    }
}
