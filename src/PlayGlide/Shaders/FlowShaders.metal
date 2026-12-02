#include <metal_stdlib>
using namespace metal;
constant bool flowNV12 [[function_constant(0)]];
constant bool flowSelectOcclusion [[function_constant(1)]];
static constexpr sampler flowLinearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
// Bit-level IEEE 754 exponent checks survive Metal's default fast-math optimization.
static inline bool flowIsFiniteHalf(half value) {
    return (as_type<ushort>(value) & 0x7C00u) != 0x7C00u;
}
static inline half3 flowNV12Color(half luma, half2 chroma, uint hdrMode) {
    half y = fma(luma, half(255.0 / 219.0), half(-16.0 / 219.0));
    half2 cbcr = fma(chroma, half(255.0 / 224.0), half(-128.0 / 224.0));
    if (hdrMode == 3u) {
        half yClamped = saturate(y);
        return saturate(half3(
            fma(half(1.4746), cbcr.y, yClamped),
            fma(half(-0.5713531), cbcr.y, fma(half(-0.1645531), cbcr.x, yClamped)),
            fma(half(1.8814), cbcr.x, yClamped)));
    }
    if (hdrMode >= 1u) {
        half yPos = max(half(0.0), y);
        half yAnchored;
        half2 cBoost;
        if (hdrMode == 2u) {
            half t = saturate(yPos * half(1.0 / 0.08));
            yAnchored = yPos * mix(half(0.25), half(1.0), t);
            cBoost = cbcr * mix(half(0.75), half(1.12), t);
        } else {
            yAnchored = max(half(0.0), (yPos - half(0.042)) * half(1.0 / 0.958));
            cBoost = cbcr * half(1.12);
        }
        half3 rgb = saturate(half3(
            fma(half(1.4746), cBoost.y, yAnchored),
            fma(half(-0.57135), cBoost.y, fma(half(-0.16455), cBoost.x, yAnchored)),
            fma(half(1.8814), cBoost.x, yAnchored)));
        return saturate(pow(rgb, half3(1.10)));
    }
    return saturate(half3(
        fma(half(1.5748), cbcr.y, y),
        fma(half(-0.468124), cbcr.y, fma(half(-0.187324), cbcr.x, y)),
        fma(half(1.8556), cbcr.x, y)));
}
// chromaOffset moves from chroma texel centers to the sample positions of the surface's 4:2:0 siting.
static inline half3 flowColorAt(texture2d<half, access::sample> image, texture2d<half, access::sample> chroma, float2 uv,
                                float2 chromaOffset, uint hdrMode) {
    half3 value = image.sample(flowLinearSampler, uv).rgb;
    if (!flowNV12) return value;
    return flowNV12Color(value.r, chroma.sample(flowLinearSampler, uv + chromaOffset).rg, hdrMode);
}
static inline half flowValid(float2 p) { return all(p >= 0.0f) && all(p <= 1.0f) ? half(1.0) : half(0.0); }
static inline float2 flowAt(texture2d<half, access::sample> field, float2 uv) {
    half2 value = field.sample(flowLinearSampler, uv).xy;
    return (flowIsFiniteHalf(value.x) && flowIsFiniteHalf(value.y)) ? float2(value) : float2(0.0f);
}
kernel void downscale(texture2d<half, access::sample> image [[texture(0)]],
                      texture2d<half, access::write> output [[texture(1)]],
                      texture2d<half, access::sample> chroma [[texture(2), function_constant(flowNV12)]],
                      constant float2 &chromaOffset [[buffer(0)]],
                      constant uint &flags [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
    uint hdrMode = flags & 7u;
    bool antialiasDownscale = (flags & 8u) != 0u;
    float2 outSize = float2(output.get_width(), output.get_height());
    float2 base = (float2(gid) + 0.5f) / outSize;
    half3 color;
    if (image.get_width() == output.get_width() && image.get_height() == output.get_height()) {
        color = flowColorAt(image, chroma, base, chromaOffset, hdrMode);
    } else if (antialiasDownscale && (image.get_width() > output.get_width() * 4u
                                      || image.get_height() > output.get_height() * 4u)) {
        // 4x4 bilinear tap grid covers up to 8x8 source pixels (full 4K -> 270p anti-aliased coverage).
        float2 cell = 1.0f / outSize;
        half3 accum = half3(0.0);
        for (int dy = 0; dy < 4; ++dy) {
            float oy = ((float(dy) + 0.5f) * 0.25f - 0.5f) * cell.y;
            for (int dx = 0; dx < 4; ++dx) {
                float ox = ((float(dx) + 0.5f) * 0.25f - 0.5f) * cell.x;
                accum += flowColorAt(image, chroma, base + float2(ox, oy), chromaOffset, hdrMode);
            }
        }
        color = accum * half(1.0 / 16.0);
    } else {
        float2 offset = 0.25f / outSize;
        color = (flowColorAt(image, chroma, base + float2(-offset.x, -offset.y), chromaOffset, hdrMode)
               + flowColorAt(image, chroma, base + float2( offset.x, -offset.y), chromaOffset, hdrMode)
               + flowColorAt(image, chroma, base + float2(-offset.x,  offset.y), chromaOffset, hdrMode)
               + flowColorAt(image, chroma, base + float2( offset.x,  offset.y), chromaOffset, hdrMode)) * half(0.25);
    }
    output.write(half4(saturate(color), half(1.0)), gid);
}
kernel void interpolate(texture2d<half, access::sample> a [[texture(0)]],
                        texture2d<half, access::sample> b [[texture(1)]],
                        texture2d<half, access::sample> forward [[texture(2)]],
                        texture2d<half, access::sample> backward [[texture(3)]],
                        texture2d<half, access::write> output [[texture(4)]],
                        texture2d<half, access::sample> aChroma [[texture(5), function_constant(flowNV12)]],
                        texture2d<half, access::sample> bChroma [[texture(6), function_constant(flowNV12)]],
                        constant float4 &parameters [[buffer(0)]],
                        constant float4 &chromaOffsets [[buffer(1)]],
                        constant uint &flags [[buffer(2)]],
                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) return;
    uint hdrMode = flags & 7u;
    bool alignNV12Static = (flags & 8u) != 0u;
    half staticThreshold = (flowNV12 && alignNV12Static) ? half(0.014) : half(0.006);
    float2 uv = (float2(gid) + 0.5f) / float2(output.get_width(), output.get_height());
    float2 invFlowSize = 1.0f / parameters.yz;
    float phase = parameters.x;
    float2 aOffset = chromaOffsets.xy, bOffset = chromaOffsets.zw;
    float2 originalForward = flowAt(forward, uv), originalBackward = flowAt(backward, uv);
    float motionSum = length(originalForward) + length(originalBackward);
    bool lowMotion = motionSum < 0.1f;
    if (!lowMotion && motionSum < parameters.w) {
        // An unchanged pixel under small estimated motion keeps its exact source value, so static
        // fine detail does not alternate between source and resampled images.
        half3 originalA = flowColorAt(a, aChroma, uv, aOffset, hdrMode);
        half3 originalB = flowColorAt(b, bChroma, uv, bOffset, hdrMode);
        if (length(originalA - originalB) < staticThreshold) {
            output.write(half4(originalA, half(1.0)), gid);
            return;
        }
    }
    half3 fallbackColor = half3(0.0);
    if (lowMotion) {
        half3 originalA = flowColorAt(a, aChroma, uv, aOffset, hdrMode);
        half3 originalB = flowColorAt(b, bChroma, uv, bOffset, hdrMode);
        if (length(originalA - originalB) < staticThreshold) {
            output.write(half4(originalA, half(1.0)), gid);
            return;
        }
        fallbackColor = phase < 0.5f ? originalA : originalB;
    }
    float2 p = mix(uv, uv - phase * originalForward * invFlowSize, 0.8f);
    float2 q = mix(uv, uv - (1.0f - phase) * originalBackward * invFlowSize, 0.8f);
    for (int i = 1; i < 4; ++i) {
        p = mix(p, uv - phase * flowAt(forward, p) * invFlowSize, 0.8f);
        q = mix(q, uv - (1.0f - phase) * flowAt(backward, q) * invFlowSize, 0.8f);
    }
    float2 f = flowAt(forward, p);
    float2 r = flowAt(backward, q);
    float2 nextP = p + f * invFlowSize, previousQ = q + r * invFlowSize;
    half3 ca = flowColorAt(a, aChroma, p, aOffset, hdrMode), cb = flowColorAt(b, bChroma, q, bOffset, hdrMode);
    half errorA = half(min(length(f + flowAt(backward, nextP)), 100.0f));
    half errorB = half(min(length(r + flowAt(forward, previousQ)), 100.0f));
    half photoA = length(ca - flowColorAt(b, bChroma, nextP, bOffset, hdrMode));
    half photoB = length(cb - flowColorAt(a, aChroma, previousQ, aOffset, hdrMode));
    half hPhase = half(phase);
    half wa = flowValid(p) * flowValid(nextP) * exp(fma(half(-8.0), photoA, half(-0.7) * errorA)) * (half(1.0) - hPhase);
    half wb = flowValid(q) * flowValid(previousQ) * exp(fma(half(-8.0), photoB, half(-0.7) * errorB)) * hPhase;
    if (!flowIsFiniteHalf(wa)) wa = half(0.0);
    if (!flowIsFiniteHalf(wb)) wb = half(0.0);
    half weightSum = wa + wb;
    half3 color;
    if (weightSum < half(0.05)) {
        if (lowMotion) color = fallbackColor;
        else color = phase < 0.5f ? flowColorAt(a, aChroma, uv, aOffset, hdrMode) : flowColorAt(b, bChroma, uv, bOffset, hdrMode);
    } else {
        color = (wa * ca + wb * cb) / weightSum;
        if (flowSelectOcclusion && !lowMotion && length(ca - cb) > half(0.08)) {
            // Cancel the blend's phase bias before comparing the two directions.
            half confidenceA = wa * hPhase;
            half confidenceB = wb * (half(1.0) - hPhase);
            if (confidenceA > half(4.0) * confidenceB) color = ca;
            else if (confidenceB > half(4.0) * confidenceA) color = cb;
        }
    }
    output.write(half4(saturate(color), half(1.0)), gid);
}
