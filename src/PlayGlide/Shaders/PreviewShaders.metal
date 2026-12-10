#include <metal_stdlib>
using namespace metal;
struct SourceUniforms {
    float4 fitRect;
    float4 fitMax;
    float4 uvRect;
    float4 clampRect;
    float4 flags;
};
struct PreviewUniforms {
    SourceUniforms primary;
    SourceUniforms original;
    float4 split;
    float4 post;
};
struct HybridPreviewUniforms {
    SourceUniforms primary;
    float4 split;
    float4 offsets;
    float4 weights;
    float4 post;
};
constant bool previewHasMotion [[function_constant(0)]];
constant bool previewHasForwardMotion [[function_constant(1)]];
constant bool previewSampleMid [[function_constant(2)]];
// EXP-5 specialization constants (default ON; `PLAYGLIDE_SPECIALIZED_PREVIEW_PSO=0` opts out): when
// `previewUseSpec == false`, `previewFragment` and `previewHybridFragment` compile the exact
// runtime-uniform paths; when `true`, dead uniform branches are pruned at PSO compile time.
constant bool previewUseSpec [[function_constant(3)]];
constant bool previewSpecCompare [[function_constant(4)]];
constant bool previewSpecWindowAA [[function_constant(5)]];
constant bool previewSpecHasRCAS [[function_constant(6)]];
constant uint previewSpecHDRMode [[function_constant(7)]];
constant uint previewSpecColorMode [[function_constant(8)]];
constant bool previewSpecPrimaryIsNV12 [[function_constant(9)]];
constant bool previewSpecBilateralChroma [[function_constant(10)]];
constant bool previewSpecHDR10Deband [[function_constant(11)]];
constant bool previewSpecPreDetailHDRDeband [[function_constant(12)]];
constant bool previewSpecFull2LSBDither [[function_constant(13)]];
constant bool previewSpecDitherEnabled [[function_constant(14)]];
constant bool previewSpecShaderGatherOpt [[function_constant(15)]];
constant bool previewSpecEdgeRefine [[function_constant(16)]];
constant bool previewSpecHudDehalo [[function_constant(17)]];
constant bool previewSpecSpatialMovingDetail [[function_constant(18)]];
constant bool previewSpecIconEnvelope [[function_constant(19)]];
constant bool previewSpecAdaptiveCAS [[function_constant(20)]];
constant bool previewSpecIdentityLow [[function_constant(21)]];
constant bool previewSpecMotionOOBGuard [[function_constant(22)]];
constant bool previewSpecStaticContourGuard [[function_constant(23)]];
constant bool previewSpecHaloSuppress [[function_constant(24)]];
constant bool previewSpecBilateralFlowRescue [[function_constant(25)]];
constant bool previewSpecVTBorderGuard [[function_constant(26)]];
constant bool previewSpecSameMotionLowSize [[function_constant(27)]];
constant bool previewHasAnchorMap [[function_constant(28)]];
struct PreviewVertex {
    float4 position [[position]];
};
static constexpr sampler previewSampler(coord::normalized, address::clamp_to_edge, filter::linear);
static constexpr sampler previewNearestSampler(coord::normalized, address::clamp_to_edge, filter::nearest);
vertex PreviewVertex previewVertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[3] = {
        float2(-1.0f, -1.0f),
        float2(3.0f, -1.0f),
        float2(-1.0f, 3.0f)
    };
    PreviewVertex out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    return out;
}
static inline half3 rec709ToSRGB(half3 value) {
    float3 v = clamp(float3(value), 0.0f, 1.0f);
    // Match macOS CGColorSpace.itur_709 (BT.1886 gamma 2.4) -> sRGB to <= 1/255 across 0..255.
    float3 low = 12.92f * powr(v, 2.4f);
    float3 high = fma(1.055f, v, -0.055f);
    return half3(saturate(select(high, low, v <= 0.0906066f)));
}
static inline half3 encodeSDRToBT2020PQ(half3 rgb, bool fromRec709) {
    float3 v = clamp(float3(rgb), 0.0f, 1.0f);
    float3 lin709;
    if (fromRec709) {
        lin709 = powr(v, float3(2.4f));
    } else {
        float3 low = v * (1.0f / 12.92f);
        float3 high = powr((v + 0.055f) * (1.0f / 1.055f), float3(2.4f));
        lin709 = select(high, low, v <= 0.04045f);
    }
    // ITU-R BT.2087 Rec.709 -> BT.2020 linear primaries scaled to 100-nit reference white / 10000 nits.
    float3 lin2020 = float3(
        dot(lin709, float3(0.6274039f, 0.3292830f, 0.0433131f)),
        dot(lin709, float3(0.0690973f, 0.9195404f, 0.0113623f)),
        dot(lin709, float3(0.0163914f, 0.0880133f, 0.8955953f)));
    float3 y = max(lin2020, 0.0f) * 0.01f;
    constexpr float m1 = 0.1593017578125f;
    constexpr float m2 = 78.84375f;
    constexpr float c1 = 0.8359375f;
    constexpr float c2 = 18.8515625f;
    constexpr float c3 = 18.6875f;
    float3 ym1 = powr(y, float3(m1));
    float3 pq = powr((c1 + c2 * ym1) / (1.0f + c3 * ym1), float3(m2));
    return half3(saturate(select(pq, float3(0.0f), y <= 0.0f)));
}
static inline half3 decodeBT2020PQToSRGB(half3 pqRGB) {
    float3 v = clamp(float3(pqRGB), 0.0f, 1.0f);
    constexpr float invM1 = 1.0f / 0.1593017578125f;
    constexpr float invM2 = 1.0f / 78.84375f;
    constexpr float c1 = 0.8359375f;
    constexpr float c2 = 18.8515625f;
    constexpr float c3 = 18.6875f;
    float3 p = powr(v, float3(invM2));
    float3 num = max(p - c1, 0.0f);
    float3 den = max(c2 - c3 * p, 1e-6f);
    // Normalize ST.2084 linear luminance to ITU-R BT.2408 203-nit SDR reference white.
    float3 lin2020 = powr(num / den, float3(invM1)) * (10000.0f / 203.0f);
    float y = dot(lin2020, float3(0.2627f, 0.6780f, 0.0593f));
    if (y > 0.75f) {
        float yKnee = 0.75f + 0.25f * (y - 0.75f) / (0.25f + (y - 0.75f));
        lin2020 *= yKnee / y;
    }
    // Linear BT.2020 -> Rec.709 / sRGB primaries, then sRGB OETF.
    float3 lin709 = saturate(float3(
        dot(lin2020, float3(1.6604910f, -0.5876411f, -0.0728499f)),
        dot(lin2020, float3(-0.1245505f, 1.1328999f, -0.0083494f)),
        dot(lin2020, float3(-0.0181508f, -0.1005789f, 1.1187297f))));
    float3 low = lin709 * 12.92f;
    float3 high = fma(1.055f, powr(lin709, float3(1.0f / 2.4f)), -0.055f);
    return half3(saturate(select(high, low, lin709 <= 0.0031308f)));
}
static inline half3 encodeSDRToLinearBT2020(half3 rgb, bool fromRec709) {
    float3 v = clamp(float3(rgb), 0.0f, 1.0f);
    float3 lin709;
    if (fromRec709) {
        lin709 = powr(v, float3(2.4f));
    } else {
        float3 low = v * (1.0f / 12.92f);
        float3 high = powr((v + 0.055f) * (1.0f / 1.055f), float3(2.4f));
        lin709 = select(high, low, v <= 0.04045f);
    }
    // ITU-R BT.2087 Rec.709 -> BT.2020 linear primaries normalized to 100-nit diffuse white (1.0 = 100 nits).
    float3 lin2020 = float3(
        dot(lin709, float3(0.6274039f, 0.3292830f, 0.0433131f)),
        dot(lin709, float3(0.0690973f, 0.9195404f, 0.0113623f)),
        dot(lin709, float3(0.0163914f, 0.0880133f, 0.8955953f)));
    return half3(max(lin2020, 0.0f));
}
static inline half3 decodeBT2020PQToLinear100(half3 pqRGB) {
    float3 v = clamp(float3(pqRGB), 0.0f, 1.0f);
    constexpr float invM1 = 1.0f / 0.1593017578125f;
    constexpr float invM2 = 1.0f / 78.84375f;
    constexpr float c1 = 0.8359375f;
    constexpr float c2 = 18.8515625f;
    constexpr float c3 = 18.6875f;
    float3 p = powr(v, float3(invM2));
    float3 num = max(p - c1, 0.0f);
    float3 den = max(c2 - c3 * p, 1e-6f);
    // ST.2084 EOTF normalized to CAEDRMetadata opticalOutputScale = 100 nits (1.0 = 100 nits, 10.0 = 1000 nits).
    return half3(min(powr(num / den, float3(invM1)) * 100.0f, float3(100.0f)));
}
static inline half3 finalizePreviewColor(half3 rgb, float colorMode) {
    if (colorMode > 6.5f) {
        return encodeSDRToLinearBT2020(rgb, true);
    }
    if (colorMode > 5.5f) {
        return encodeSDRToLinearBT2020(rgb, false);
    }
    if (colorMode > 4.5f) {
        return decodeBT2020PQToLinear100(rgb);
    }
    if (colorMode > 3.5f) {
        return decodeBT2020PQToSRGB(rgb);
    }
    if (colorMode > 2.5f) {
        return encodeSDRToBT2020PQ(rgb, true);
    }
    if (colorMode > 1.5f) {
        return encodeSDRToBT2020PQ(rgb, false);
    }
    if (colorMode > 0.5f) {
        return rec709ToSRGB(rgb);
    }
    return rgb;
}
static inline half3 decodeYCbCr(half y, half2 cbcr, uint hdrMode) {
    if (hdrMode == 3u) {
        // ITU-R BT.2100 / BT.2020 reference PQ decode: exact non-constant-luminance matrix,
        // no chroma boost, and no shadow gamma crush (PLAYGLIDE_HDR10_REFERENCE_PQ=1 / Reference style).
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
            // C1-smooth near-black toe: Y=16 maps to strict 0.0 OLED black while keeping Y=17..33 shadow steps.
            half t = saturate(yPos * half(1.0 / 0.08));
            yAnchored = yPos * mix(half(0.25), half(1.0), t);
            cBoost = cbcr * mix(half(0.75), half(1.12), t);
        } else {
            // Legacy hard black-floor clamp (PLAYGLIDE_HDR10_SOFT_TOE=0).
            yAnchored = max(half(0.0), (yPos - half(0.042)) * half(1.0 / 0.958));
            cBoost = cbcr * half(1.12);
        }
        half3 rgb = saturate(half3(
            fma(half(1.4746), cBoost.y, yAnchored),
            fma(half(-0.57135), cBoost.y, fma(half(-0.16455), cBoost.x, yAnchored)),
            fma(half(1.8814), cBoost.x, yAnchored)));
        // Subtle S-curve in PQ domain deepens shadow contrast while preserving 100..1000 nit highlights.
        return saturate(powr(rgb, half3(1.10)));
    }
    return saturate(half3(
        fma(half(1.5748), cbcr.y, y),
        fma(half(-0.468124), cbcr.y, fma(half(-0.187324), cbcr.x, y)),
        fma(half(1.8556), cbcr.x, y)));
}
static inline half2 sampleBilateralChroma(
    texture2d<half, access::sample> lumaTex,
    texture2d<half, access::sample> chromaTex,
    float2 uv, float2 chromaOffset, half centerRawY,
    bool gatherOpt = true
) {
    float2 cSize = float2(chromaTex.get_width(), chromaTex.get_height());
    float2 invCSize = 1.0f / cSize;
    float2 cPos = (uv + chromaOffset) * cSize - 0.5f;
    float2 cBase = floor(cPos);
    float2 f = saturate(cPos - cBase);
    float2 c00 = (cBase + 0.5f) * invCSize;
    float2 c10 = c00 + float2(invCSize.x, 0.0f);
    float2 c01 = c00 + float2(0.0f, invCSize.y);
    float2 c11 = c00 + invCSize;

    half sw00 = half((1.0f - f.x) * (1.0f - f.y));
    half sw10 = half(f.x * (1.0f - f.y));
    half sw01 = half((1.0f - f.x) * f.y);
    half sw11 = half(f.x * f.y);

    half y00 = lumaTex.sample(previewSampler, c00 - chromaOffset).r;
    half y10 = lumaTex.sample(previewSampler, c10 - chromaOffset).r;
    half y01 = lumaTex.sample(previewSampler, c01 - chromaOffset).r;
    half y11 = lumaTex.sample(previewSampler, c11 - chromaOffset).r;

    half d00 = centerRawY - y00;
    half d10 = centerRawY - y10;
    half d01 = centerRawY - y01;
    half d11 = centerRawY - y11;
    // Smooth-luma early-out: when all four 4:2:0 luma corners match centerRawY within ~4/255,
    // bilateral weights collapse to bilinear, saving three nearest chroma fetches per pixel.
    if (max(max(abs(d00), abs(d10)), max(abs(d01), abs(d11))) < half(0.016)) {
        return chromaTex.sample(previewSampler, uv + chromaOffset).rg;
    }
    half w00 = sw00 / fma(d00 * d00, half(1200.0), half(1.0));
    half w10 = sw10 / fma(d10 * d10, half(1200.0), half(1.0));
    half w01 = sw01 / fma(d01 * d01, half(1200.0), half(1.0));
    half w11 = sw11 / fma(d11 * d11, half(1200.0), half(1.0));
    half wSum = w00 + w10 + w01 + w11;

    if (gatherOpt) {
        float2 gatherUV = (cBase + 1.0f) * invCSize;
        half4 gU = chromaTex.gather(previewSampler, gatherUV, int2(0), component::x);
        half4 gV = chromaTex.gather(previewSampler, gatherUV, int2(0), component::y);
        // Metal gather returns: x=(0,1), y=(1,1), z=(1,0), w=(0,0).
        half4 w = half4(w01, w11, w10, w00);
        return half2(dot(gU, w), dot(gV, w)) / max(wSum, half(1e-4));
    }
    half2 uv00 = chromaTex.sample(previewNearestSampler, c00).rg;
    half2 uv10 = chromaTex.sample(previewNearestSampler, c10).rg;
    half2 uv01 = chromaTex.sample(previewNearestSampler, c01).rg;
    half2 uv11 = chromaTex.sample(previewNearestSampler, c11).rg;
    return (uv00 * w00 + uv10 * w10 + uv01 * w01 + uv11 * w11) / max(wSum, half(1e-4));
}
// Gradient-preserving 2-tap symmetric integer-offset luma debanding for 8-bit UVC HDR10 PQ inputs.
// Uses two L1-coherent nearest texel taps (zero bilinear edge bleed, zero trig, branchless ALU) so
// 1..2 LSB PQ quantization bands blend continuously into 10-bit output while fine text/edges (>3 LSB)
// strictly bypass.
static inline half debandHDR10LumaWithStep(
    texture2d<half, access::sample> lumaTex,
    float2 uv, float2 px, float4 clampRect, float2 texStep, half rawY, bool linearTap = false
) {
    float h0 = fract(52.9829189f * fract(dot(px, float2(0.06711056f, 0.00583715f))));
    float h1 = fract(h0 * 1.6180339f + 0.37f);
    float dx = floor(1.0f + 9.0f * h0);
    float sy = fract(h1 * 2.0f);
    float dy = floor(1.0f + 9.0f * sy) * ((h1 >= 0.5f) ? 1.0f : -1.0f);
    float2 dir = float2(dx, dy) * texStep;

    half y0 = linearTap
        ? lumaTex.sample(previewSampler, clamp(uv + dir, clampRect.xy, clampRect.zw)).r
        : lumaTex.sample(previewNearestSampler, clamp(uv + dir, clampRect.xy, clampRect.zw)).r;
    half y1 = linearTap
        ? lumaTex.sample(previewSampler, clamp(uv - dir, clampRect.xy, clampRect.zw)).r
        : lumaTex.sample(previewNearestSampler, clamp(uv - dir, clampRect.xy, clampRect.zw)).r;
    half maxDiffY = max(abs(y0 - rawY), abs(y1 - rawY));
    half wY = half(1.0) - smoothstep(half(1.8 / 255.0), half(3.2 / 255.0), maxDiffY);
    return mix(rawY, (y0 + y1) * half(0.5), wY);
}
static inline half debandHDR10Luma(
    texture2d<half, access::sample> lumaTex,
    float2 uv, float2 px, float4 clampRect, half rawY
) {
    float2 texStep = 1.0f / float2(lumaTex.get_width(), lumaTex.get_height());
    return debandHDR10LumaWithStep(lumaTex, uv, px, clampRect, texStep, rawY, false);
}
static inline half3 sampleSourcePreFinalize(
    texture2d<half, access::sample> primaryTex,
    texture2d<half, access::sample> chromaTex,
    SourceUniforms src,
    float2 px,
    bool bilateralChroma = false,
    bool hdr10Deband = false,
    bool gatherOpt = true,
    bool useSpec = false,
    bool specWindowAA = false,
    bool specIsNV12 = false,
    uint specHDRMode = 0u
) {
    if (px.x < src.fitRect.x || px.x >= src.fitMax.x || px.y < src.fitRect.y || px.y >= src.fitMax.y) {
        return half3(0.0h);
    }
    float2 normalized = (px - src.fitRect.xy) * src.fitRect.zw;
    float2 uv = clamp(fma(normalized, src.uvRect.zw, src.uvRect.xy), src.clampRect.xy, src.clampRect.zw);
    half3 rgb;
    uint hdrMode = useSpec ? specHDRMode : (src.flags.x > 1.5f ? uint(src.flags.x - 0.5f) : 0u);
    bool downscaleAA = useSpec ? specWindowAA : (src.fitMax.z > 0.0f);
    bool isNV12 = useSpec ? specIsNV12 : (src.flags.x > 0.5f);
    if (downscaleAA) {
        float2 d = src.fitMax.zw;
        float2 uv0 = clamp(uv + float2(-d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv1 = clamp(uv + float2( d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv2 = clamp(uv + float2(-d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv3 = clamp(uv + float2( d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        if (isNV12) {
            half luma = (primaryTex.sample(previewSampler, uv0).r
                       + primaryTex.sample(previewSampler, uv1).r
                       + primaryTex.sample(previewSampler, uv2).r
                       + primaryTex.sample(previewSampler, uv3).r) * half(0.25);
            half2 chroma = (chromaTex.sample(previewSampler, uv0 + src.flags.zw).rg
                          + chromaTex.sample(previewSampler, uv1 + src.flags.zw).rg
                          + chromaTex.sample(previewSampler, uv2 + src.flags.zw).rg
                          + chromaTex.sample(previewSampler, uv3 + src.flags.zw).rg) * half(0.25);
            half y = fma(luma, half(255.0 / 219.0), half(-16.0 / 219.0));
            half2 cbcr = fma(chroma, half(255.0 / 224.0), half(-128.0 / 224.0));
            rgb = decodeYCbCr(y, cbcr, hdrMode);
        } else {
            rgb = (primaryTex.sample(previewSampler, uv0).rgb
                 + primaryTex.sample(previewSampler, uv1).rgb
                 + primaryTex.sample(previewSampler, uv2).rgb
                 + primaryTex.sample(previewSampler, uv3).rgb) * half(0.25);
        }
    } else if (isNV12) {
        half rawY = primaryTex.sample(previewSampler, uv).r;
        // flags.zw moves from chroma texel centers to the surface's 4:2:0 sample positions.
        half2 chroma = bilateralChroma
            ? sampleBilateralChroma(primaryTex, chromaTex, uv, src.flags.zw, rawY, gatherOpt)
            : chromaTex.sample(previewSampler, uv + src.flags.zw).rg;
        if (hdr10Deband && hdrMode >= 1u) {
            rawY = debandHDR10Luma(primaryTex, uv, px, src.clampRect, rawY);
        }
        half y = fma(rawY, half(255.0 / 219.0), half(-16.0 / 219.0));
        half2 cbcr = fma(chroma, half(255.0 / 224.0), half(-128.0 / 224.0));
        rgb = decodeYCbCr(y, cbcr, hdrMode);
    } else {
        rgb = primaryTex.sample(previewSampler, uv).rgb;
    }
    return rgb;
}
static inline half triangularDither(float2 px, bool full2LSB = false) {
    float n0 = fract(52.9829189f * fract(dot(px, float2(0.06711056f, 0.00583715f))));
    float n1 = fract(52.9829189f * fract(dot(px + float2(17.0f, 31.0f), float2(0.06711056f, 0.00583715f))));
    return half(full2LSB ? (n0 - n1) : ((n0 - n1) * 0.5f));
}
// 5-tap overshoot-clamped RCAS with high-contrast static-text guard (zero ringing, zero white halos).
static inline half previewRCASLuma(half3 rgb, bool bt2020) {
    return bt2020 ? dot(rgb, half3(0.2627, 0.6780, 0.0593))
                  : dot(rgb, half3(0.2126, 0.7152, 0.0722));
}
static inline half3 previewApplyRCAS(half3 c, half3 n, half3 s, half3 e, half3 w, half strength, bool bt2020) {
    half lC = previewRCASLuma(c, bt2020);
    half lN = previewRCASLuma(n, bt2020);
    half lS = previewRCASLuma(s, bt2020);
    half lE = previewRCASLuma(e, bt2020);
    half lW = previewRCASLuma(w, bt2020);
    half lMin = min(lC, min(min(lN, lS), min(lE, lW)));
    half lMax = max(lC, max(max(lN, lS), max(lE, lW)));
    half contrast = lMax - lMin;
    half textGuard = half(1.0) - smoothstep(half(0.55), half(0.75), contrast);
    half amp = clamp(min(lMin, half(1.0) - lMax) / max(lMax, half(1e-4)), half(0.0), half(1.0));
    half lobe = -half(0.1875) * strength * sqrt(amp) * textGuard;
    half3 out = (c + lobe * (n + s + e + w)) / (half(1.0) + half(4.0) * lobe);
    half3 rgbMin = min(c, min(min(n, s), min(e, w)));
    half3 rgbMax = max(c, max(max(n, s), max(e, w)));
    return clamp(out, rgbMin, rgbMax);
}
static inline half previewApplyLumaRCAS(half c, half n, half s, half e, half w, half strength) {
    half lMin = min(c, min(min(n, s), min(e, w)));
    half lMax = max(c, max(max(n, s), max(e, w)));
    half contrast = lMax - lMin;
    half textGuard = half(1.0) - smoothstep(half(0.55), half(0.75), contrast);
    half amp = clamp(min(lMin, half(1.0) - lMax) / max(lMax, half(1e-4)), half(0.0), half(1.0));
    half lobe = -half(0.1875) * strength * sqrt(amp) * textGuard;
    return clamp((c + lobe * (n + s + e + w)) / (half(1.0) + half(4.0) * lobe), lMin, lMax);
}
fragment half4 previewFragment(
    PreviewVertex in [[stage_in]],
    texture2d<half, access::sample> primaryTex [[texture(0)]],
    texture2d<half, access::sample> primaryChroma [[texture(1)]],
    texture2d<half, access::sample> originalTex [[texture(2)]],
    texture2d<half, access::sample> originalChroma [[texture(3)]],
    constant PreviewUniforms &uniforms [[buffer(0)]]
) {
    float2 px = in.position.xy;
    uint postFlags = uint(uniforms.post.y + 0.5f);
    bool bilateralChroma = previewUseSpec ? previewSpecBilateralChroma : ((postFlags & 1u) != 0u);
    bool hdr10Deband = previewUseSpec ? previewSpecHDR10Deband : ((postFlags & 2u) != 0u);
    bool full2LSBDither = previewUseSpec ? previewSpecFull2LSBDither : ((postFlags & 8u) != 0u);
    bool shaderGatherOpt = previewUseSpec ? previewSpecShaderGatherOpt : ((postFlags & 16u) != 0u);
    bool useOriginal = (!previewUseSpec || previewSpecCompare) && uniforms.split.x > 0.5f && px.x < uniforms.split.y;
    SourceUniforms activeSrc = useOriginal ? uniforms.original : uniforms.primary;
    bool sampleSpec = previewUseSpec && !previewSpecCompare;
    half3 rgb = useOriginal
        ? sampleSourcePreFinalize(originalTex, originalChroma, activeSrc, px, bilateralChroma, hdr10Deband, shaderGatherOpt)
        : sampleSourcePreFinalize(
            primaryTex, primaryChroma, activeSrc, px, bilateralChroma, hdr10Deband, shaderGatherOpt,
            sampleSpec, previewSpecWindowAA, previewSpecPrimaryIsNV12, previewSpecHDRMode);
    if ((!previewUseSpec || previewSpecHasRCAS) && uniforms.post.x > 0.001f
        && px.x >= activeSrc.fitRect.x && px.x < activeSrc.fitMax.x
        && px.y >= activeSrc.fitRect.y && px.y < activeSrc.fitMax.y) {
        bool rcasBilateral = shaderGatherOpt ? false : bilateralChroma;
        bool rcasDeband = shaderGatherOpt ? false : hdr10Deband;
        half3 n = useOriginal
            ? sampleSourcePreFinalize(originalTex, originalChroma, activeSrc, px + float2(0.0f, -1.0f), rcasBilateral, rcasDeband, shaderGatherOpt)
            : sampleSourcePreFinalize(
                primaryTex, primaryChroma, activeSrc, px + float2(0.0f, -1.0f), rcasBilateral, rcasDeband, shaderGatherOpt,
                sampleSpec, previewSpecWindowAA, previewSpecPrimaryIsNV12, previewSpecHDRMode);
        half3 s = useOriginal
            ? sampleSourcePreFinalize(originalTex, originalChroma, activeSrc, px + float2(0.0f, 1.0f), rcasBilateral, rcasDeband, shaderGatherOpt)
            : sampleSourcePreFinalize(
                primaryTex, primaryChroma, activeSrc, px + float2(0.0f, 1.0f), rcasBilateral, rcasDeband, shaderGatherOpt,
                sampleSpec, previewSpecWindowAA, previewSpecPrimaryIsNV12, previewSpecHDRMode);
        half3 e = useOriginal
            ? sampleSourcePreFinalize(originalTex, originalChroma, activeSrc, px + float2(1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt)
            : sampleSourcePreFinalize(
                primaryTex, primaryChroma, activeSrc, px + float2(1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt,
                sampleSpec, previewSpecWindowAA, previewSpecPrimaryIsNV12, previewSpecHDRMode);
        half3 w = useOriginal
            ? sampleSourcePreFinalize(originalTex, originalChroma, activeSrc, px + float2(-1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt)
            : sampleSourcePreFinalize(
                primaryTex, primaryChroma, activeSrc, px + float2(-1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt,
                sampleSpec, previewSpecWindowAA, previewSpecPrimaryIsNV12, previewSpecHDRMode);
        bool bt2020 = activeSrc.flags.x > 1.5f || activeSrc.flags.x < -0.5f;
        rgb = previewApplyRCAS(rgb, n, s, e, w, half(uniforms.post.x), bt2020);
    }
    rgb = finalizePreviewColor(rgb, sampleSpec ? float(previewSpecColorMode) : activeSrc.flags.y);
    if ((!previewUseSpec || previewSpecDitherEnabled) && uniforms.split.z > 0.0f) {
        rgb = saturate(rgb + half3(triangularDither(px, full2LSBDither) * half(uniforms.split.z)));
    }
    return half4(rgb, half(1.0));
}
// Bit-level IEEE 754 exponent checks survive Metal's default fast-math optimization.
static inline bool previewIsFiniteHalf2(half2 value) {
    return (as_type<ushort>(value.x) & 0x7C00u) != 0x7C00u
        && (as_type<ushort>(value.y) & 0x7C00u) != 0x7C00u;
}
static inline bool previewIsFiniteMotion(half2 raw, float2 value, bool safeFinite) {
    if (safeFinite) return previewIsFiniteHalf2(raw);
    return isfinite(value.x) && isfinite(value.y);
}
static inline half previewNv12Luma(half luma) {
    return fma(luma, half(255.0 / 219.0), half(-16.0 / 219.0));
}
static inline void sampleStaticPlane(
    texture2d<half, access::sample> lumaTex,
    texture2d<half, access::sample> chromaTex,
    float2 uv, float2 chromaOffset, SourceUniforms src, bool windowAA, bool bilateralChroma,
    thread half &outY, thread half2 &outUV
) {
    if (windowAA) {
        float2 d = src.fitMax.zw;
        float2 uv0 = clamp(uv + float2(-d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv1 = clamp(uv + float2( d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv2 = clamp(uv + float2(-d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv3 = clamp(uv + float2( d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        outY = (lumaTex.sample(previewSampler, uv0).r
              + lumaTex.sample(previewSampler, uv1).r
              + lumaTex.sample(previewSampler, uv2).r
              + lumaTex.sample(previewSampler, uv3).r) * half(0.25);
        outUV = (chromaTex.sample(previewSampler, uv0 + chromaOffset).rg
               + chromaTex.sample(previewSampler, uv1 + chromaOffset).rg
               + chromaTex.sample(previewSampler, uv2 + chromaOffset).rg
               + chromaTex.sample(previewSampler, uv3 + chromaOffset).rg) * half(0.25);
    } else {
        outY = lumaTex.sample(previewSampler, uv).r;
        outUV = bilateralChroma
            ? sampleBilateralChroma(lumaTex, chromaTex, uv, chromaOffset, outY)
            : chromaTex.sample(previewSampler, uv + chromaOffset).rg;
    }
}
static inline half previewReverseSmoothstep(half hi, half lo, half x) {
    return half(1.0) - smoothstep(lo, hi, x);
}
static inline bool previewUVInBounds(float2 p) {
    return all(p >= 0.0f) && all(p <= 1.0f);
}
static inline half3 previewLowBlur(
    texture2d<half, access::sample> luma, texture2d<half, access::sample> chroma,
    float2 uv, uint hdrMode
) {
    float2 step = 1.0f / float2(luma.get_width(), luma.get_height());
    half y = (luma.sample(previewSampler, uv + float2(-step.x, -step.y)).r
            + luma.sample(previewSampler, uv + float2(step.x, -step.y)).r
            + luma.sample(previewSampler, uv + float2(-step.x, step.y)).r
            + luma.sample(previewSampler, uv + float2(step.x, step.y)).r) * half(0.25);
    half2 cbcr = fma(chroma.sample(previewSampler, uv).rg, half(255.0 / 224.0), half(-128.0 / 224.0));
    return decodeYCbCr(previewNv12Luma(y), cbcr, hdrMode);
}
// Local 3x3 envelope breakout with low-contrast background gating: keeps static fine text at staticW == 1.0
// while preserving fast-moving midpoint icons gliding over smooth static backgrounds.
static inline half previewIconEnvelopeRelease(
    texture2d<half, access::sample> lowA, texture2d<half, access::sample> lowAChroma,
    texture2d<half, access::sample> lowB, texture2d<half, access::sample> lowBChroma,
    texture2d<half, access::sample> lowMid, texture2d<half, access::sample> lowMidChroma,
    float2 uv
) {
    // Exact center early-out: neighbor extrema can only widen [min, max], so if the center
    // midpoint sample already lies within the breakout thresholds of lowA/lowB at uv, the full
    // 3x3 + +/-2 envelope is mathematically guaranteed to return 0.0.
    half midY = saturate(previewNv12Luma(lowMid.sample(previewSampler, uv).r));
    half a0 = saturate(previewNv12Luma(lowA.sample(previewSampler, uv).r));
    half b0 = saturate(previewNv12Luma(lowB.sample(previewSampler, uv).r));
    half minY = min(a0, b0);
    half maxY = max(a0, b0);
    half2 midC = lowMidChroma.sample(previewSampler, uv).rg;
    half2 ca0 = lowAChroma.sample(previewSampler, uv).rg;
    half2 cb0 = lowBChroma.sample(previewSampler, uv).rg;
    half2 minC = min(ca0, cb0);
    half2 maxC = max(ca0, cb0);
    half centerLumaBreak = max(half(0.0), max(minY - midY, midY - maxY));
    half2 centerChromaOver = max(half2(0.0), max(minC - midC, midC - maxC)) * half(255.0 / 224.0);
    if (centerLumaBreak <= half(0.065) && length(centerChromaOver) <= half(0.055)) {
        return half(0.0);
    }
    float2 lStep = 1.0f / float2(lowA.get_width(), lowA.get_height());
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            float2 p = uv + float2(float(dx), float(dy)) * lStep;
            half ya = saturate(previewNv12Luma(lowA.sample(previewSampler, p).r));
            half yb = saturate(previewNv12Luma(lowB.sample(previewSampler, p).r));
            minY = min(minY, min(ya, yb));
            maxY = max(maxY, max(ya, yb));
        }
    }
    // Include +/-2 cardinal neighbors to cover VT's 2-texel blur footprint around static fine text.
    const float2 haloOffsets[4] = {
        float2(-2.0f, 0.0f), float2(2.0f, 0.0f), float2(0.0f, -2.0f), float2(0.0f, 2.0f)
    };
    for (int i = 0; i < 4; ++i) {
        float2 p = uv + haloOffsets[i] * lStep;
        half ya = saturate(previewNv12Luma(lowA.sample(previewSampler, p).r));
        half yb = saturate(previewNv12Luma(lowB.sample(previewSampler, p).r));
        minY = min(minY, min(ya, yb));
        maxY = max(maxY, max(ya, yb));
    }
    half rangeY = maxY - minY;
    if (rangeY >= half(0.08)) return half(0.0);
    float2 cStep = 1.0f / float2(lowAChroma.get_width(), lowAChroma.get_height());
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            if (dx == 0 && dy == 0) continue;
            float2 p = uv + float2(float(dx), float(dy)) * cStep;
            half2 ca = lowAChroma.sample(previewSampler, p).rg;
            half2 cb = lowBChroma.sample(previewSampler, p).rg;
            minC = min(minC, min(ca, cb));
            maxC = max(maxC, max(ca, cb));
        }
    }
    half2 rangeC = (maxC - minC) * half(255.0 / 224.0);
    half maxRangeC = max(rangeC.x, rangeC.y);
    if (maxRangeC >= half(0.07)) return half(0.0);
    half lumaBreak = max(half(0.0), max(minY - midY, midY - maxY));
    half2 chromaOver = max(half2(0.0), max(minC - midC, midC - maxC)) * half(255.0 / 224.0);
    half chromaBreak = length(chromaOver);
    half bgSmooth = (half(1.0) - smoothstep(half(0.03), half(0.08), rangeY))
        * (half(1.0) - smoothstep(half(0.03), half(0.07), maxRangeC));
    half breakout = max(
        smoothstep(half(0.065), half(0.14), lumaBreak),
        smoothstep(half(0.055), half(0.12), chromaBreak));
    return bgSmooth * breakout;
}
static inline float previewCatmullRomQuad(
    texture2d<half, access::sample> image, float2 uv, bool antiRing, bool gatherOpt,
    thread half4 &outQuad, thread float2 &outCenter, thread float2 &outFrac, thread float2 &outInvSize
) {
    float2 size = float2(image.get_width(), image.get_height());
    outInvSize = 1.0f / size;
    float2 position = uv * size;
    float2 center = floor(position - 0.5f) + 0.5f;
    float2 f = position - center;
    outCenter = center;
    outFrac = f;
    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);
    float2 w12 = w1 + w2;
    float2 p0 = (center - 1.0f) * outInvSize, p12 = (center + w2 / w12) * outInvSize, p3 = (center + 2.0f) * outInvSize;
    float result = float(image.sample(previewSampler, float2(p0.x, p0.y)).r) * w0.x * w0.y;
    result += float(image.sample(previewSampler, float2(p12.x, p0.y)).r) * w12.x * w0.y;
    result += float(image.sample(previewSampler, float2(p3.x, p0.y)).r) * w3.x * w0.y;
    result += float(image.sample(previewSampler, float2(p0.x, p12.y)).r) * w0.x * w12.y;
    result += float(image.sample(previewSampler, float2(p12.x, p12.y)).r) * w12.x * w12.y;
    result += float(image.sample(previewSampler, float2(p3.x, p12.y)).r) * w3.x * w12.y;
    result += float(image.sample(previewSampler, float2(p0.x, p3.y)).r) * w0.x * w3.y;
    result += float(image.sample(previewSampler, float2(p12.x, p3.y)).r) * w12.x * w3.y;
    result += float(image.sample(previewSampler, float2(p3.x, p3.y)).r) * w3.x * w3.y;
    outQuad = half4(0.0);
    if (antiRing) {
        float lo, hi;
        if (gatherOpt) {
            half4 g = image.gather(previewSampler, (center + 0.5f) * outInvSize, int2(0), component::x);
            outQuad = g;
            lo = float(min(min(g.x, g.y), min(g.z, g.w)));
            hi = float(max(max(g.x, g.y), max(g.z, g.w)));
        } else {
            float2 c00 = center * outInvSize;
            float2 c11 = (center + 1.0f) * outInvSize;
            float s00 = float(image.sample(previewNearestSampler, float2(c00.x, c00.y)).r);
            float s10 = float(image.sample(previewNearestSampler, float2(c11.x, c00.y)).r);
            float s01 = float(image.sample(previewNearestSampler, float2(c00.x, c11.y)).r);
            float s11 = float(image.sample(previewNearestSampler, float2(c11.x, c11.y)).r);
            lo = min(min(s00, s10), min(s01, s11));
            hi = max(max(s00, s10), max(s01, s11));
        }
        result = clamp(result, lo, hi);
    }
    return result;
}
static inline float previewCatmullRom(
    texture2d<half, access::sample> image, float2 uv, bool antiRing, bool gatherOpt = true
) {
    half4 quad;
    float2 center, frac, invSize;
    return previewCatmullRomQuad(image, uv, antiRing, gatherOpt, quad, center, frac, invSize);
}
static inline half previewPatchDiff(texture2d<half, access::sample> img, float2 uv, float2 step,
                             half m0, half m1, half m2, half m3, half m4,
                             half wg1, half wg2, half wg3, half wg4, half invW) {
    half d = abs(img.sample(previewSampler, uv).r - m0);
    d += wg1 * abs(img.sample(previewSampler, uv + float2(step.x, 0.0f)).r - m1);
    d += wg2 * abs(img.sample(previewSampler, uv - float2(step.x, 0.0f)).r - m2);
    d += wg3 * abs(img.sample(previewSampler, uv + float2(0.0f, step.y)).r - m3);
    d += wg4 * abs(img.sample(previewSampler, uv - float2(0.0f, step.y)).r - m4);
    return d * invW;
}
// ITU-R BT.2100-2 Table 6 NCL R'G'B' Chebyshev contrast: recovers full signal edge contrast when
// saturated low-luma UI edges split across Y' and Cb/Cr under BT.2020/ST.2084 PQ (ITU-R BT.2087).
static inline half previewBT2100RGBContrast(half dY, half2 dC) {
    half dR = abs(fma(half(1.4746), dC.y, dY));
    half dG = abs(fma(half(-0.57135), dC.y, fma(half(-0.16455), dC.x, dY)));
    half dB = abs(fma(half(1.8814), dC.x, dY));
    return max(dR, max(dG, dB));
}
static inline uint previewStaticContrastAnchorKind(
    texture2d<half, access::sample> lowA,
    texture2d<half, access::sample> lowAChroma,
    texture2d<half, access::sample> lowB,
    texture2d<half, access::sample> lowBChroma,
    float2 uv,
    float2 lowStep,
    bool chromaStaticAnchor = false
) {
    half cA = saturate(previewNv12Luma(lowA.sample(previewSampler, uv).r));
    half cB = saturate(previewNv12Luma(lowB.sample(previewSampler, uv).r));
    if (abs(cA - cB) >= half(0.015)) return 0u;
    half centerY = (cA + cB) * half(0.5);
    bool centerChromaStatic = false;
    half2 centerC = half2(half(0.5));
    if (chromaStaticAnchor) {
        half2 cCA = lowAChroma.sample(previewSampler, uv).rg;
        half2 cCB = lowBChroma.sample(previewSampler, uv).rg;
        half2 dCC = abs(cCA - cCB) * half(255.0 / 224.0);
        centerC = (cCA + cCB) * half(0.5);
        half2 cSat = abs(centerC - half2(half(128.0 / 255.0))) * half(255.0 / 224.0);
        centerChromaStatic = max(dCC.x, dCC.y) < half(0.018) && max(cSat.x, cSat.y) >= half(0.045);
    }
    const float2 dirs[4] = {
        float2(1.0f, 0.0f), float2(-1.0f, 0.0f), float2(0.0f, 1.0f), float2(0.0f, -1.0f)
    };
    const float dists[6] = { 1.0f, 2.5f, 4.5f, 6.5f, 8.5f, 10.5f };
    bool alive[4] = { false, false, false, false };
    half prevY[4] = { centerY, centerY, centerY, centerY };
    half2 prevC[4] = { centerC, centerC, centerC, centerC };
    int adjStatic = 0;
    bool hitLuma = false;
    bool hitChroma = false;
    for (int d = 0; d < 4; ++d) {
        float2 p = uv + dirs[d] * lowStep;
        half ya = saturate(previewNv12Luma(lowA.sample(previewSampler, p).r));
        half yb = saturate(previewNv12Luma(lowB.sample(previewSampler, p).r));
        if (abs(ya - yb) < half(0.015)) {
            half sm = (ya + yb) * half(0.5);
            alive[d] = true;
            prevY[d] = sm;
            adjStatic += 1;
            if (abs(sm - centerY) >= half(0.10)) {
                hitLuma = true;
            }
            if (chromaStaticAnchor && centerChromaStatic) {
                half2 ca = lowAChroma.sample(previewSampler, p).rg;
                half2 cb = lowBChroma.sample(previewSampler, p).rg;
                half2 dcp = abs(ca - cb) * half(255.0 / 224.0);
                if (max(dcp.x, dcp.y) < half(0.018)) {
                    half2 scm = (ca + cb) * half(0.5);
                    prevC[d] = scm;
                    half2 dC = (scm - centerC) * half(255.0 / 224.0);
                    if (max(abs(dC.x), abs(dC.y)) >= half(0.035)
                        && previewBT2100RGBContrast(sm - centerY, dC) >= half(0.10)) {
                        hitChroma = true;
                    }
                }
            }
        } else {
            float2 pb = uv + dirs[d] * (0.5f * lowStep);
            half ba = saturate(previewNv12Luma(lowA.sample(previewSampler, pb).r));
            half bb = saturate(previewNv12Luma(lowB.sample(previewSampler, pb).r));
            if (abs(ba - bb) < half(0.015)) {
                half bsm = (ba + bb) * half(0.5);
                if (abs(bsm - centerY) >= half(0.10)) {
                    hitLuma = true;
                }
                if (chromaStaticAnchor && centerChromaStatic) {
                    half2 ca = lowAChroma.sample(previewSampler, pb).rg;
                    half2 cb = lowBChroma.sample(previewSampler, pb).rg;
                    half2 dcp = abs(ca - cb) * half(255.0 / 224.0);
                    if (max(dcp.x, dcp.y) < half(0.018)) {
                        half2 bcm = (ca + cb) * half(0.5);
                        half2 dC = (bcm - centerC) * half(255.0 / 224.0);
                        if (max(abs(dC.x), abs(dC.y)) >= half(0.035)
                            && previewBT2100RGBContrast(bsm - centerY, dC) >= half(0.10)) {
                            hitChroma = true;
                        }
                    }
                }
            }
        }
    }
    if (adjStatic < 2) return 0u;
    if (hitChroma) return 2u;
    if (hitLuma) return 1u;
    for (int s = 1; s < 6; ++s) {
        bool anyAlive = false;
        bool stepHitLuma = false;
        float dist = dists[s];
        for (int d = 0; d < 4; ++d) {
            if (!alive[d]) continue;
            float2 p = uv + dirs[d] * (dist * lowStep);
            half ya = saturate(previewNv12Luma(lowA.sample(previewSampler, p).r));
            half yb = saturate(previewNv12Luma(lowB.sample(previewSampler, p).r));
            if (abs(ya - yb) < half(0.015)) {
                half sm = (ya + yb) * half(0.5);
                bool lumaHit = abs(sm - centerY) >= half(0.10) && abs(sm - prevY[d]) >= half(0.05);
                if (lumaHit) {
                    if (!(chromaStaticAnchor && centerChromaStatic)) return 1u;
                    stepHitLuma = true;
                }
                if (chromaStaticAnchor && centerChromaStatic) {
                    half2 ca = lowAChroma.sample(previewSampler, p).rg;
                    half2 cb = lowBChroma.sample(previewSampler, p).rg;
                    half2 dcp = abs(ca - cb) * half(255.0 / 224.0);
                    if (max(dcp.x, dcp.y) < half(0.018)) {
                        half2 scm = (ca + cb) * half(0.5);
                        half2 dC = (scm - centerC) * half(255.0 / 224.0);
                        half2 sC = (scm - prevC[d]) * half(255.0 / 224.0);
                        if (max(abs(dC.x), abs(dC.y)) >= half(0.035)
                            && previewBT2100RGBContrast(sm - centerY, dC) >= half(0.10)
                            && previewBT2100RGBContrast(sm - prevY[d], sC) >= half(0.05)) {
                            return 2u;
                        }
                        prevC[d] = scm;
                    }
                }
                prevY[d] = sm;
                anyAlive = true;
            } else {
                alive[d] = false;
                float2 pb = uv + dirs[d] * ((dist - 1.0f) * lowStep);
                half ba = saturate(previewNv12Luma(lowA.sample(previewSampler, pb).r));
                half bb = saturate(previewNv12Luma(lowB.sample(previewSampler, pb).r));
                if (abs(ba - bb) < half(0.015)) {
                    half bsm = (ba + bb) * half(0.5);
                    bool lumaHit = abs(bsm - centerY) >= half(0.10) && abs(bsm - prevY[d]) >= half(0.05);
                    if (lumaHit) {
                        if (!(chromaStaticAnchor && centerChromaStatic)) return 1u;
                        stepHitLuma = true;
                    }
                    if (chromaStaticAnchor && centerChromaStatic) {
                        half2 ca = lowAChroma.sample(previewSampler, pb).rg;
                        half2 cb = lowBChroma.sample(previewSampler, pb).rg;
                        half2 dcp = abs(ca - cb) * half(255.0 / 224.0);
                        if (max(dcp.x, dcp.y) < half(0.018)) {
                            half2 bcm = (ca + cb) * half(0.5);
                            half2 dC = (bcm - centerC) * half(255.0 / 224.0);
                            half2 sC = (bcm - prevC[d]) * half(255.0 / 224.0);
                            if (max(abs(dC.x), abs(dC.y)) >= half(0.035)
                                && previewBT2100RGBContrast(bsm - centerY, dC) >= half(0.10)
                                && previewBT2100RGBContrast(bsm - prevY[d], sC) >= half(0.05)) {
                                return 2u;
                            }
                        }
                    }
                }
            }
        }
        if (stepHitLuma) return 1u;
        if (!anyAlive) break;
    }
    return 0u;
}
static inline bool previewHasStaticContrastAnchor(
    texture2d<half, access::sample> lowA,
    texture2d<half, access::sample> lowAChroma,
    texture2d<half, access::sample> lowB,
    texture2d<half, access::sample> lowBChroma,
    float2 uv,
    float2 lowStep,
    bool chromaStaticAnchor = false
) {
    return previewStaticContrastAnchorKind(lowA, lowAChroma, lowB, lowBChroma, uv, lowStep, chromaStaticAnchor) != 0u;
}
static inline half previewNativeStaticNeighborGate(
    texture2d<half, access::sample> a,
    texture2d<half, access::sample> b,
    float2 uv,
    float2 step2,
    float4 clampRect
) {
    float2 uN = clamp(uv + float2(0.0f, -step2.y), clampRect.xy, clampRect.zw);
    float2 uS = clamp(uv + float2(0.0f,  step2.y), clampRect.xy, clampRect.zw);
    float2 uE = clamp(uv + float2( step2.x, 0.0f), clampRect.xy, clampRect.zw);
    float2 uW = clamp(uv + float2(-step2.x, 0.0f), clampRect.xy, clampRect.zw);
    half dN = abs(a.sample(previewSampler, uN).r - b.sample(previewSampler, uN).r) * half(255.0 / 219.0);
    half dS = abs(a.sample(previewSampler, uS).r - b.sample(previewSampler, uS).r) * half(255.0 / 219.0);
    half dE = abs(a.sample(previewSampler, uE).r - b.sample(previewSampler, uE).r) * half(255.0 / 219.0);
    half dW = abs(a.sample(previewSampler, uW).r - b.sample(previewSampler, uW).r) * half(255.0 / 219.0);
    half lo1 = min(dN, dS), hi1 = max(dN, dS);
    half lo2 = min(dE, dW), hi2 = max(dE, dW);
    half secondMin = min(max(lo1, lo2), min(hi1, hi2));
    return previewReverseSmoothstep(half(0.026), half(0.012), secondMin);
}
static inline half previewNativeStaticLocalContrast(
    texture2d<half, access::sample> a,
    texture2d<half, access::sample> aChroma,
    texture2d<half, access::sample> b,
    texture2d<half, access::sample> bChroma,
    float2 uv,
    float2 stepPx,
    float4 clampRect,
    float4 chromaOffsets,
    half centerY,
    bool chromaStaticAnchor = false,
    int minStaticCount = 2
) {
    const float2 dirs[8] = {
        float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(0.0f, 2.0f), float2(0.0f, -2.0f),
        float2(4.0f, 0.0f), float2(-4.0f, 0.0f), float2(0.0f, 4.0f), float2(0.0f, -4.0f)
    };
    half minY = centerY;
    half maxY = centerY;
    bool centerChromaStatic = false;
    half2 cm0 = half2(half(0.5));
    half maxRGBSpan = half(0.0);
    if (chromaStaticAnchor) {
        half2 ca0 = aChroma.sample(previewSampler, uv + chromaOffsets.xy).rg;
        half2 cb0 = bChroma.sample(previewSampler, uv + chromaOffsets.zw).rg;
        half2 dC0 = abs(ca0 - cb0) * half(255.0 / 224.0);
        cm0 = half(0.5) * (ca0 + cb0);
        half2 cSat = abs(cm0 - half2(half(128.0 / 255.0))) * half(255.0 / 224.0);
        centerChromaStatic = max(dC0.x, dC0.y) < half(0.018) && max(cSat.x, cSat.y) >= half(0.045);
    }
    int staticCount = 0;
    for (int i = 0; i < 8; ++i) {
        float2 p = clamp(uv + dirs[i] * stepPx, clampRect.xy, clampRect.zw);
        half ya = a.sample(previewNearestSampler, p).r;
        half yb = b.sample(previewNearestSampler, p).r;
        if (abs(ya - yb) * half(255.0 / 219.0) < half(0.018)) {
            half ym = half(0.5) * (ya + yb);
            minY = min(minY, ym);
            maxY = max(maxY, ym);
            if (chromaStaticAnchor && centerChromaStatic) {
                half2 ca = aChroma.sample(previewSampler, p + chromaOffsets.xy).rg;
                half2 cb = bChroma.sample(previewSampler, p + chromaOffsets.zw).rg;
                half2 dcp = abs(ca - cb) * half(255.0 / 224.0);
                if (max(dcp.x, dcp.y) < half(0.018)) {
                    half2 dC = (half(0.5) * (ca + cb) - cm0) * half(255.0 / 224.0);
                    if (max(abs(dC.x), abs(dC.y)) >= half(0.035)) {
                        maxRGBSpan = max(
                            maxRGBSpan, previewBT2100RGBContrast((ym - centerY) * half(255.0 / 219.0), dC));
                    }
                }
            }
            staticCount += 1;
        }
    }
    if (staticCount < minStaticCount) return half(0.0);
    return max((maxY - minY) * half(255.0 / 219.0), maxRGBSpan);
}
static inline bool previewBilateralPatchEval(
    texture2d<half, access::sample> lowA,
    texture2d<half, access::sample> lowAChroma,
    texture2d<half, access::sample> lowB,
    texture2d<half, access::sample> lowBChroma,
    float2 uv,
    float2 dUV,
    float t,
    float2 lowStep,
    bool motionOOBGuard,
    thread half &outErr,
    thread half &outBiY,
    thread half &outContrast,
    thread half &outLaplacian
) {
    float2 uvA = uv + t * dUV;
    float2 uvB = uv - (1.0f - t) * dUV;
    if (motionOOBGuard && (!previewUVInBounds(uvA) || !previewUVInBounds(uvB))) {
        return false;
    }
    const float2 offs[5] = {
        float2(0.0f, 0.0f),
        float2( lowStep.x, 0.0f), float2(-lowStep.x, 0.0f),
        float2(0.0f,  lowStep.y), float2(0.0f, -lowStep.y)
    };
    half sumY = half(0.0);
    half sumNbrY = half(0.0);
    half minY = half(1.0);
    half maxY = half(0.0);
    half centerBiY = half(0.0);
    for (int i = 0; i < 5; ++i) {
        half ya = saturate(previewNv12Luma(lowA.sample(previewSampler, uvA + offs[i]).r));
        half yb = saturate(previewNv12Luma(lowB.sample(previewSampler, uvB + offs[i]).r));
        sumY += abs(ya - yb);
        half ym = half(0.5) * (ya + yb);
        if (i == 0) { centerBiY = ym; } else { sumNbrY += ym; }
        minY = min(minY, ym);
        maxY = max(maxY, ym);
    }
    half2 cA = lowAChroma.sample(previewSampler, uvA).rg;
    half2 cB = lowBChroma.sample(previewSampler, uvB).rg;
    half2 dC = abs(cA - cB) * half(255.0 / 224.0);
    half lumaErr = sumY * half(0.2);
    half chromaErr = max(dC.x, dC.y);
    outErr = max(lumaErr, fma(half(0.72), lumaErr, half(0.35) * chromaErr));
    outBiY = centerBiY;
    outContrast = maxY - minY;
    outLaplacian = abs(fma(half(4.0), centerBiY, -sumNbrY));
    return true;
}
// Single-iteration Tikhonov-damped Symmetric Bilateral Lucas-Kanade step (Bouguet 2001 §2.2-2.3,
// Baker & Matthews IJCV 2004, Bruhn-Weickert-Schnorr IJCV 2005, Park et al. ECCV 2020 BMBC).
// Dimensionally exact for any pyramid level (1056p lowA/lowB or 4K fullA/fullB).
static inline bool previewLKStep(
    texture2d<half, access::sample> texA,
    texture2d<half, access::sample> texB,
    float2 uv,
    float2 motionScaleXY,
    float t,
    bool motionOOBGuard,
    float maxStepTexels,
    thread float2 &rv
) {
    float2 rDUV = rv * motionScaleXY;
    float2 rUVA = uv + t * rDUV;
    float2 rUVB = uv - (1.0f - t) * rDUV;
    if (motionOOBGuard && (!previewUVInBounds(rUVA) || !previewUVInBounds(rUVB))) {
        return false;
    }
    float2 stepUV = 1.0f / float2(texA.get_width(), texA.get_height());
    float aG[9], bG[9];
    for (int dy = -1; dy <= 1; ++dy) {
        for (int dx = -1; dx <= 1; ++dx) {
            float2 o = float2(float(dx), float(dy)) * stepUV;
            int idx = (dy + 1) * 3 + (dx + 1);
            aG[idx] = float(saturate(previewNv12Luma(texA.sample(previewSampler, rUVA + o).r)));
            bG[idx] = float(saturate(previewNv12Luma(texB.sample(previewSampler, rUVB + o).r)));
        }
    }
    float gxx = 0.0f, gxy = 0.0f, gyy = 0.0f, bx = 0.0f, by = 0.0f;
    {
        float r = aG[4] - bG[4];
        float gx = t * 0.5f * (aG[5] - aG[3]) + (1.0f - t) * 0.5f * (bG[5] - bG[3]);
        float gy = t * 0.5f * (aG[7] - aG[1]) + (1.0f - t) * 0.5f * (bG[7] - bG[1]);
        gxx += 2.0f * gx * gx;
        gxy += 2.0f * gx * gy;
        gyy += 2.0f * gy * gy;
        bx += 2.0f * gx * r;
        by += 2.0f * gy * r;
    }
    for (int cy = 0; cy < 2; ++cy) {
        for (int cx = 0; cx < 2; ++cx) {
            int i00 = cy * 3 + cx;
            int i10 = i00 + 1;
            int i01 = i00 + 3;
            int i11 = i01 + 1;
            float r = 0.25f * ((aG[i00] + aG[i10] + aG[i01] + aG[i11])
                             - (bG[i00] + bG[i10] + bG[i01] + bG[i11]));
            float gax = 0.5f * ((aG[i10] - aG[i00]) + (aG[i11] - aG[i01]));
            float gay = 0.5f * ((aG[i01] - aG[i00]) + (aG[i11] - aG[i10]));
            float gbx = 0.5f * ((bG[i10] - bG[i00]) + (bG[i11] - bG[i01]));
            float gby = 0.5f * ((bG[i01] - bG[i00]) + (bG[i11] - bG[i10]));
            float gx = t * gax + (1.0f - t) * gbx;
            float gy = t * gay + (1.0f - t) * gby;
            gxx += gx * gx;
            gxy += gx * gy;
            gyy += gy * gy;
            bx += gx * r;
            by += gy * r;
        }
    }
    const float lambda = 0.0025f;
    float a11 = gxx + lambda;
    float a22 = gyy + lambda;
    float det = a11 * a22 - gxy * gxy;
    if (det < 1e-8f) return true;
    float2 dvTex = float2(-(a22 * bx - gxy * by), -(a11 * by - gxy * bx)) / det;
    float dvLen = length(dvTex);
    if (((as_type<uint>(dvLen) & 0x7F800000u) == 0x7F800000u) || dvLen < 0.04f) return true;
    if (dvLen > maxStepTexels) dvTex *= (maxStepTexels / dvLen);
    rv += dvTex * (stepUV / max(motionScaleXY, float2(1e-7f)));
    return true;
}
kernel void previewSelectMotion(
    texture2d<half, access::sample> lowA [[texture(0)]],
    texture2d<half, access::sample> lowAChroma [[texture(1)]],
    texture2d<half, access::sample> lowB [[texture(2)]],
    texture2d<half, access::sample> lowBChroma [[texture(3)]],
    texture2d<half, access::sample> lowMid [[texture(4)]],
    texture2d<half, access::sample> motion [[texture(5)]],
    texture2d<half, access::write> detailOut [[texture(6)]],
    texture2d<half, access::sample> forwardMotion [[texture(7), function_constant(previewHasForwardMotion)]],
    texture2d<half, access::sample> fullA [[texture(8)]],
    texture2d<half, access::sample> fullB [[texture(9)]],
    constant float4 &weights [[buffer(0)]],
    constant float4 &motionScale [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = detailOut.get_width(), h = detailOut.get_height();
    if (gid.x >= w || gid.y >= h) return;
    float2 lowSize = float2(lowA.get_width(), lowA.get_height());
    float2 lowStep = 1.0f / lowSize;
    float2 uv = (float2(gid) + 0.5f) / float2(w, h);
    uint motionFlags = uint(motionScale.w + 0.5f);
    uint hdrMode = motionFlags & 3u;
    bool hudDehalo = (motionFlags & 8u) != 0u;
    bool safeFinite = (motionFlags & 16u) != 0u;
    bool strictFB = (motionFlags & 32u) != 0u;
    bool mvGridAlign = (motionFlags & 64u) != 0u;
    bool motionOOBGuard = (motionFlags & 256u) != 0u;
    bool staticContourGuard = (motionFlags & 512u) != 0u;
    bool bilateralFlowRescue = (motionFlags & 1024u) != 0u;
    bool subpixelMVRefine = (motionFlags & 2048u) != 0u;
    bool hd1080SharpnessRescue = (motionFlags & 4096u) != 0u;
    bool chromaStaticAnchor = (motionFlags & 16384u) != 0u;
    bool lowStatic = false;
    if (weights.y > 0.5f) {
        half3 la = previewLowBlur(lowA, lowAChroma, uv, hdrMode);
        half3 lb = previewLowBlur(lowB, lowBChroma, uv, hdrMode);
        lowStatic = length(la - lb) < half(0.012);
    }
    float fwdScale = motionScale.z;
    float2 gridSize = float2(motion.get_width(), motion.get_height());
    float2 gridStep = 1.0f / gridSize;
    float2 mvUVScale = float2(1.0f);
    float2 fwdMVUVScale = float2(1.0f);
    if (mvGridAlign) {
        float blockPx = (1.0f / max(motionScale.x * gridSize.x, 1e-6f)) > 8.0f ? 16.0f : 4.0f;
        mvUVScale = clamp(1.0f / (motionScale.xy * gridSize * blockPx), float2(0.5f), float2(1.0f));
        if (previewHasForwardMotion) {
            float2 fwdGridSize = float2(forwardMotion.get_width(), forwardMotion.get_height());
            float2 fwdMotionSize = (1.0f / max(motionScale.xy, float2(1e-6f))) / max(fwdScale, 1e-6f);
            float fwdBlockPx = (fwdMotionSize.x / max(fwdGridSize.x, 1e-6f)) > 8.0f ? 16.0f : 4.0f;
            fwdMVUVScale = clamp(fwdMotionSize / (fwdGridSize * fwdBlockPx), float2(0.5f), float2(1.0f));
        }
    }
    float2 mvUV = uv * mvUVScale;
    float2 fwdMVUV = uv * fwdMVUVScale;
    half2 centerRaw = motion.sample(previewNearestSampler, mvUV).rg;
    float2 centerV = float2(centerRaw);
    bool centerFinite = previewIsFiniteMotion(centerRaw, centerV, safeFinite);
    bool centerSmall = !centerFinite || (abs(centerV.x) < 0.25f && abs(centerV.y) < 0.25f);
    float2 gridFrac = fract(mvUV * gridSize);
    float sx = gridFrac.x < 0.5f ? -1.0f : 1.0f;
    float sy = gridFrac.y < 0.5f ? -1.0f : 1.0f;
    if (staticContourGuard && lowStatic) {
        float maxLocalMV = centerFinite ? length(centerV) : 0.0f;
        const float2 localMVOffsets[4] = {
            float2(sx, 0.0f), float2(0.0f, sy), float2(-sx, 0.0f), float2(0.0f, -sy)
        };
        for (int n = 0; n < 4; ++n) {
            half2 nr = motion.sample(previewNearestSampler, mvUV + localMVOffsets[n] * gridStep).rg;
            float2 nv = float2(nr);
            if (previewIsFiniteMotion(nr, nv, safeFinite)) {
                maxLocalMV = max(maxLocalMV, length(nv));
            }
        }
        half lmY = previewSampleMid ? lowMid.sample(previewSampler, uv).r : lowMid.read(gid).r;
        half laY = lowA.sample(previewSampler, uv).r;
        half midDiff = abs(lmY - laY) * half(255.0 / 219.0);
        bool needsAnchorCheck = midDiff >= half(0.024);
        if (!needsAnchorCheck && maxLocalMV >= 1.25f) {
            if (midDiff >= half(0.010)) {
                needsAnchorCheck = true;
            } else {
                half gE = abs(lowA.sample(previewSampler, uv + float2( lowStep.x, 0.0f)).r - laY);
                half gW = abs(lowA.sample(previewSampler, uv + float2(-lowStep.x, 0.0f)).r - laY);
                half gS = abs(lowA.sample(previewSampler, uv + float2(0.0f,  lowStep.y)).r - laY);
                half gN = abs(lowA.sample(previewSampler, uv + float2(0.0f, -lowStep.y)).r - laY);
                needsAnchorCheck = max(max(gE, gW), max(gS, gN)) * half(255.0 / 219.0) >= half(0.014);
            }
        }
        bool chromaAnchorHit = false;
        if (needsAnchorCheck) {
            uint anchorKind = previewStaticContrastAnchorKind(
                lowA, lowAChroma, lowB, lowBChroma, uv, lowStep, chromaStaticAnchor);
            lowStatic = anchorKind != 0u;
            chromaAnchorHit = anchorKind == 2u;
        }
        if (chromaAnchorHit && chromaStaticAnchor && !centerSmall) {
            // Saturated low-luma static HUD lacks a strong luma edge for VTMotionEstimationSession to
            // zero its 16x16 macroblock MV, letting moving background flow bleed into centerV. Require
            // an actual chromatic-edge static anchor (`chromaAnchorHit`, excluding luma-only boundaries)
            // plus >= 2 surrounding +/-2 macroblocks carrying moving background flow before locking.
            int movingRing = 0;
            const float2 bgCheck[4] = {
                float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(0.0f, 2.0f), float2(0.0f, -2.0f)
            };
            for (int r = 0; r < 4; ++r) {
                half2 rr = motion.sample(previewNearestSampler, mvUV + bgCheck[r] * gridStep).rg;
                float2 fv = float2(rr);
                if (previewIsFiniteMotion(rr, fv, safeFinite) && length(fv) >= 2.0f) {
                    movingRing += 1;
                }
            }
            if (movingRing >= 2) {
                detailOut.write(half4(half(0.0), half(0.0), half(2.0), half(0.0)), gid);
                return;
            }
        }
    }
    if (lowStatic && centerSmall) {
        detailOut.write(half4(half(0.0), half(0.0), half(2.0), half(0.0)), gid);
        return;
    }
    half2 centerFwdRaw = previewHasForwardMotion
        ? forwardMotion.sample(previewNearestSampler, fwdMVUV).rg : half2(half(0.0));
    float2 centerFwdV = previewHasForwardMotion ? -float2(centerFwdRaw) * fwdScale : float2(0.0f);
    float t = weights.x;
    half m0, m1, m2, m3, m4;
    if (previewSampleMid) {
        m0 = lowMid.sample(previewSampler, uv).r;
        m1 = lowMid.sample(previewSampler, uv + float2(lowStep.x, 0.0f)).r;
        m2 = lowMid.sample(previewSampler, uv - float2(lowStep.x, 0.0f)).r;
        m3 = lowMid.sample(previewSampler, uv + float2(0.0f, lowStep.y)).r;
        m4 = lowMid.sample(previewSampler, uv - float2(0.0f, lowStep.y)).r;
    } else {
        uint x0 = gid.x, y0 = gid.y;
        uint xm = x0 > 0 ? x0 - 1 : 0;
        uint xp = x0 + 1 < w ? x0 + 1 : w - 1;
        uint ym = y0 > 0 ? y0 - 1 : 0;
        uint yp = y0 + 1 < h ? y0 + 1 : h - 1;
        m0 = lowMid.read(uint2(x0, y0)).r;
        m1 = lowMid.read(uint2(xp, y0)).r;
        m2 = lowMid.read(uint2(xm, y0)).r;
        m3 = lowMid.read(uint2(x0, yp)).r;
        m4 = lowMid.read(uint2(x0, ym)).r;
    }
    half wg1 = half(1.0) / (half(1.0) + half(16.0) * abs(m1 - m0));
    half wg2 = half(1.0) / (half(1.0) + half(16.0) * abs(m2 - m0));
    half wg3 = half(1.0) / (half(1.0) + half(16.0) * abs(m3 - m0));
    half wg4 = half(1.0) / (half(1.0) + half(16.0) * abs(m4 - m0));
    half invW = half(1.0) / (half(1.0) + wg1 + wg2 + wg3 + wg4);
    const float2 probeOffsets[6] = {
        float2(0.0f, 0.0f), float2(sx, 0.0f), float2(0.0f, sy), float2(sx, sy),
        float2(-sx, 0.0f), float2(0.0f, -sy)
    };
    float2 bestDUV = float2(0.0f);
    float2 bestV = float2(0.0f);
    half bestScore = half(1.0);
    half bestErrA = half(1.0);
    half bestErrB = half(1.0);
    float2 lastV = float2(1e6f);
    int totalCandidates = previewHasForwardMotion ? 7 : 6;
    for (int i = 0; i < totalCandidates; ++i) {
        if (i == 4 && bestScore < half(0.015)) break;
        if (i == 5 && bestScore < half(0.022)) break;
        half2 rawV;
        float2 v;
        if (i == 0) {
            rawV = centerRaw;
            v = centerV;
        } else if (i < 4) {
            rawV = motion.sample(previewNearestSampler, mvUV + probeOffsets[i] * gridStep).rg;
            v = float2(rawV);
        } else if (previewHasForwardMotion && i == 4) {
            rawV = centerFwdRaw;
            v = centerFwdV;
        } else {
            int idx = previewHasForwardMotion ? (i - 1) : i;
            rawV = motion.sample(previewNearestSampler, mvUV + probeOffsets[idx] * gridStep).rg;
            v = float2(rawV);
        }
        if (!previewIsFiniteMotion(rawV, v, safeFinite) || (abs(v.x) < 0.25f && abs(v.y) < 0.25f)) continue;
        if (i > 0 && ((centerFinite && abs(v.x - centerV.x) < 0.25f && abs(v.y - centerV.y) < 0.25f)
                   || (abs(v.x - lastV.x) < 0.25f && abs(v.y - lastV.y) < 0.25f)
                   || (abs(v.x - bestV.x) < 0.25f && abs(v.y - bestV.y) < 0.25f))) continue;
        lastV = v;
        float2 dUV = v * motionScale.xy;
        float2 uvA = uv + t * dUV;
        float2 uvB = uv - (1.0f - t) * dUV;
        bool validA = !motionOOBGuard || previewUVInBounds(uvA);
        bool validB = !motionOOBGuard || previewUVInBounds(uvB);
        if (!validA && !validB) continue;
        half eA = validA ? previewPatchDiff(lowA, uvA, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW) : half(1.0);
        half eB = validB ? previewPatchDiff(lowB, uvB, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW) : half(1.0);
        half score = min(eA, eB) + half(0.5) * max(eA, eB);
        if (score < bestScore) {
            bestScore = score;
            bestDUV = dUV;
            bestV = v;
            bestErrA = eA;
            bestErrB = eB;
            if (score < half(0.010)) break;
        }
    }
    if (hudDehalo && bestScore >= half(0.015) && (abs(bestV.x) >= 0.25f || abs(bestV.y) >= 0.25f)) {
        float2 uvA = uv + t * bestDUV;
        float2 uvB = uv - (1.0f - t) * bestDUV;
        if (bestErrB < half(0.018) && bestErrA > bestErrB + half(0.025)) {
            if (!motionOOBGuard || previewUVInBounds(uvA)) {
                half occA = abs(lowA.sample(previewSampler, uvA).r - lowB.sample(previewSampler, uvA).r)
                    * half(255.0 / 219.0);
                if (occA < half(0.025)) { bestScore = min(bestScore, bestErrB + half(0.006)); }
            }
        } else if (bestErrA < half(0.018) && bestErrB > bestErrA + half(0.025)) {
            if (!motionOOBGuard || previewUVInBounds(uvB)) {
                half occB = abs(lowA.sample(previewSampler, uvB).r - lowB.sample(previewSampler, uvB).r)
                    * half(255.0 / 219.0);
                if (occB < half(0.025)) { bestScore = min(bestScore, bestErrA + half(0.006)); }
            }
        }
    }
    if (hudDehalo && centerSmall && !lowStatic && bestScore >= half(0.015)) {
        // Gate far-distance (+/-2..3 macroblock) background probes on local spatial contrast plus a nearby
        // static stroke anchor so dark or subtly moving MV=0 backgrounds never pay 80 extra texture fetches.
        const float2 gateOffsets[9] = {
            float2(0.0f, 0.0f),
            float2(0.25f, 0.0f), float2(-0.25f, 0.0f), float2(0.0f, 0.25f), float2(0.0f, -0.25f),
            float2(0.50f, 0.0f), float2(-0.50f, 0.0f), float2(0.0f, 0.50f), float2(0.0f, -0.50f)
        };
        half minA = half(1.0), maxA = half(0.0);
        half minB = half(1.0), maxB = half(0.0);
        half minStaticDiff = half(1.0);
        for (int g = 0; g < 9; ++g) {
            float2 gp = uv + gateOffsets[g] * gridStep;
            half ga = lowA.sample(previewSampler, gp).r;
            half gb = lowB.sample(previewSampler, gp).r;
            minA = min(minA, ga);
            maxA = max(maxA, ga);
            minB = min(minB, gb);
            maxB = max(maxB, gb);
            minStaticDiff = min(minStaticDiff, abs(ga - gb));
        }
        half spatialContrast = max(maxA - minA, maxB - minB) * half(255.0 / 219.0);
        bool nearHighContrastHUD = spatialContrast >= half(0.18)
            && (minStaticDiff * half(255.0 / 219.0)) < half(0.045);
        // Static high-contrast HUD text locks its 16x16 macroblock (32x32 at 4K) to MV=0.
        // Step 2-3 macroblocks past text rows to borrow background MV and allow unoccluded
        // single-sided matches when the opposite endpoint lands on static HUD text.
        const float2 hudOffsets[8] = {
            float2(0.0f, 2.0f), float2(0.0f, -2.0f), float2(0.0f, 3.0f), float2(0.0f, -3.0f),
            float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(3.0f, 0.0f), float2(-3.0f, 0.0f)
        };
        float2 hudLastV = float2(1e6f);
        for (int k = 0; nearHighContrastHUD && k < 8; ++k) {
            half2 rawV = motion.sample(previewNearestSampler, mvUV + hudOffsets[k] * gridStep).rg;
            float2 v = float2(rawV);
            if (!previewIsFiniteMotion(rawV, v, safeFinite) || (abs(v.x) < 0.25f && abs(v.y) < 0.25f)) continue;
            if ((abs(v.x - hudLastV.x) < 0.25f && abs(v.y - hudLastV.y) < 0.25f)
                || (abs(v.x - bestV.x) < 0.25f && abs(v.y - bestV.y) < 0.25f)) continue;
            hudLastV = v;
            float2 dUV = v * motionScale.xy;
            float2 uvA = uv + t * dUV;
            float2 uvB = uv - (1.0f - t) * dUV;
            bool validA = !motionOOBGuard || previewUVInBounds(uvA);
            bool validB = !motionOOBGuard || previewUVInBounds(uvB);
            if (!validA && !validB) continue;
            half eA = validA ? previewPatchDiff(lowA, uvA, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW) : half(1.0);
            half eB = validB ? previewPatchDiff(lowB, uvB, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW) : half(1.0);
            half score = min(eA, eB) + half(0.5) * max(eA, eB);
            if (eB < half(0.018) && eA > eB + half(0.025) && validA) {
                half occA = abs(lowA.sample(previewSampler, uvA).r - lowB.sample(previewSampler, uvA).r)
                    * half(255.0 / 219.0);
                if (occA < half(0.025)) { score = min(score, eB + half(0.006)); }
            } else if (eA < half(0.018) && eB > eA + half(0.025) && validB) {
                half occB = abs(lowA.sample(previewSampler, uvB).r - lowB.sample(previewSampler, uvB).r)
                    * half(255.0 / 219.0);
                if (occB < half(0.025)) { score = min(score, eA + half(0.006)); }
            }
            if (score < bestScore) {
                bestScore = score;
                bestDUV = dUV;
                bestV = v;
                bestErrA = eA;
                bestErrB = eB;
                if (score < half(0.010)) break;
            }
        }
    }
    // Two-level (1056p -> 4K) Tikhonov-damped Symmetric Bilateral LK sub-pixel MV refinement
    // (Bouguet 2001 §2.2-2.3, Baker & Matthews IJCV 2004, Bruhn-Weickert-Schnorr IJCV 2005, Park et al. ECCV 2020 BMBC).
    // Level L1 (1056p) runs in L2 cache first; Level L0 (4K) runs only on high-contrast fine edges/text.
    // Always caches same-scale 1056p bilateral stats (Burt & Adelson 1983 scale consistency) for Q1b.
    bool cachedBiLowValid = false;
    half cachedBiLowErr = half(1.0), cachedBiLowY = half(0.0), cachedBiLowCon = half(0.0), cachedBiLowLap = half(0.0);
    if (subpixelMVRefine && !lowStatic && (abs(bestV.x) >= 0.25f || abs(bestV.y) >= 0.25f)) {
        half midMin = min(m0, min(min(m1, m2), min(m3, m4)));
        half midMax = max(m0, max(max(m1, m2), max(m3, m4)));
        half midSpan = (midMax - midMin) * half(255.0 / 219.0);
        if (midSpan >= half(0.038) || bestScore >= half(0.012)) {
            half eBi0 = half(1.0), biY0 = half(0.0), biCon0 = half(0.0), biLap0 = half(0.0);
            if (previewBilateralPatchEval(
                lowA, lowAChroma, lowB, lowBChroma, uv, bestDUV, t, lowStep, motionOOBGuard,
                eBi0, biY0, biCon0, biLap0)) {
                cachedBiLowValid = true;
                cachedBiLowErr = eBi0;
                cachedBiLowY = biY0;
                cachedBiLowCon = biCon0;
                cachedBiLowLap = biLap0;
                if (eBi0 > half(0.012)) {
                    float2 rv = bestV;
                    bool refValid = previewLKStep(lowA, lowB, uv, motionScale.xy, t, motionOOBGuard, 1.5f, rv);
                    bool runL0 = refValid && (midSpan >= half(0.095) || biCon0 >= half(0.18));
                    if (refValid) {
                        float2 tot0 = rv - bestV;
                        float tot0Len = length(tot0);
                        if (tot0Len > 2.25f) rv = bestV + tot0 * (2.25f / tot0Len);
                        if (runL0) {
                            refValid = previewLKStep(fullA, fullB, uv, motionScale.xy, t, motionOOBGuard, 2.0f, rv);
                        } else {
                            refValid = previewLKStep(lowA, lowB, uv, motionScale.xy, t, motionOOBGuard, 1.0f, rv);
                        }
                        float2 tot1 = rv - bestV;
                        float tot1Len = length(tot1);
                        if (tot1Len > 2.25f) rv = bestV + tot1 * (2.25f / tot1Len);
                    }
                    if (refValid && length(rv - bestV) >= 0.05f) {
                        float2 rDUV = rv * motionScale.xy;
                        float2 rUVA = uv + t * rDUV;
                        float2 rUVB = uv - (1.0f - t) * rDUV;
                        half eBi1 = half(1.0), biY1 = half(0.0), biCon1 = half(0.0), biLap1 = half(0.0);
                        if (previewBilateralPatchEval(
                            lowA, lowAChroma, lowB, lowBChroma, uv, rDUV, t, lowStep, motionOOBGuard,
                            eBi1, biY1, biCon1, biLap1)
                            && eBi1 < eBi0 * half(0.88) && eBi1 < half(0.042)) {
                            // Guard iso-luminant colored text (e.g. dark yellow lettering) so luma-only LK
                            // never slides across a chromatic stroke and worsens chroma alignment.
                            float2 origUVA = uv + t * bestDUV;
                            float2 origUVB = uv - (1.0f - t) * bestDUV;
                            half2 cD0 = abs(lowAChroma.sample(previewSampler, origUVA).rg
                                          - lowBChroma.sample(previewSampler, origUVB).rg) * half(255.0 / 224.0);
                            half2 cD1 = abs(lowAChroma.sample(previewSampler, rUVA).rg
                                          - lowBChroma.sample(previewSampler, rUVB).rg) * half(255.0 / 224.0);
                            if (max(cD1.x, cD1.y) <= max(cD0.x, cD0.y) + half(0.012)) {
                                half eA1 = previewPatchDiff(lowA, rUVA, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW);
                                half eB1 = previewPatchDiff(lowB, rUVB, lowStep, m0, m1, m2, m3, m4, wg1, wg2, wg3, wg4, invW);
                                half score1 = min(eA1, eB1) + half(0.5) * max(eA1, eB1);
                                if (score1 <= bestScore + half(0.014)
                                    && eA1 <= bestErrA + half(0.020)
                                    && eB1 <= bestErrB + half(0.020)) {
                                    bestV = rv;
                                    bestDUV = rDUV;
                                    bestErrA = eA1;
                                    bestErrB = eB1;
                                    bestScore = score1;
                                    cachedBiLowErr = eBi1;
                                    cachedBiLowY = biY1;
                                    cachedBiLowCon = biCon1;
                                    cachedBiLowLap = biLap1;
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    half wA = previewReverseSmoothstep(half(0.045), half(0.010), bestErrA);
    half wB = previewReverseSmoothstep(half(0.045), half(0.010), bestErrB);
    float2 finalUVA = uv + t * bestDUV;
    float2 finalUVB = uv - (1.0f - t) * bestDUV;
    if (motionOOBGuard) {
        if (!previewUVInBounds(finalUVA)) wA = half(0.0);
        if (!previewUVInBounds(finalUVB)) wB = half(0.0);
    }
    bool hudDisoccluded = false;
    bool chromaDisagrees = false;
    if (staticContourGuard && hudDehalo && !lowStatic && !centerSmall && bestScore < half(0.012)
        && (!motionOOBGuard || (previewUVInBounds(finalUVA) && previewUVInBounds(finalUVB)))) {
        half2 cAB = abs(lowAChroma.sample(previewSampler, finalUVA).rg - lowBChroma.sample(previewSampler, finalUVB).rg)
            * half(255.0 / 224.0);
        chromaDisagrees = max(cAB.x, cAB.y) >= half(0.035);
    }
    if (staticContourGuard && hudDehalo && !lowStatic && (centerSmall || bestScore >= half(0.012) || chromaDisagrees)) {
        const float2 ringOffsets[8] = {
            float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(0.0f, 2.0f), float2(0.0f, -2.0f),
            float2(3.0f, 0.0f), float2(-3.0f, 0.0f), float2(0.0f, 3.0f), float2(0.0f, -3.0f)
        };
        float2 candVs[9];
        int candCount = 0;
        if (centerFinite && length(centerV) >= 6.0f) {
            candVs[candCount++] = centerV;
        }
        for (int r = 0; r < 8; ++r) {
            half2 rv = motion.sample(previewNearestSampler, mvUV + ringOffsets[r] * gridStep).rg;
            float2 fv = float2(rv);
            if (previewIsFiniteMotion(rv, fv, safeFinite) && length(fv) >= 6.0f) {
                candVs[candCount++] = fv;
            }
        }
        float2 bgV = float2(0.0f);
        int bestSupport = 0;
        float bestBgMag = 0.0f;
        if (candCount >= 3) {
            for (int i = 0; i < candCount; ++i) {
                float mag = length(candVs[i]);
                float tol = max(2.5f, 0.22f * mag);
                int support = 0;
                float2 sumV = float2(0.0f);
                for (int j = 0; j < candCount; ++j) {
                    if (length(candVs[j] - candVs[i]) <= tol) {
                        support += 1;
                        sumV += candVs[j];
                    }
                }
                if (support >= 3 && (support > bestSupport || (support == bestSupport && mag > bestBgMag))) {
                    bestSupport = support;
                    bestBgMag = mag;
                    bgV = sumV / float(support);
                }
            }
        }
        if (bestSupport >= 3) {
            bool nearStaticHUD = false;
            const float2 nearHUDOffsets[8] = {
                float2(-0.5f, 0.0f), float2(0.5f, 0.0f), float2(0.0f, -0.5f), float2(0.0f, 0.5f),
                float2(-1.0f, 0.0f), float2(1.0f, 0.0f), float2(0.0f, -1.0f), float2(0.0f, 1.0f)
            };
            for (int g = 0; g < 8; ++g) {
                float2 gp = uv + nearHUDOffsets[g] * gridStep;
                if (motionOOBGuard && !previewUVInBounds(gp)) continue;
                half dgpY = abs(lowA.sample(previewSampler, gp).r - lowB.sample(previewSampler, gp).r)
                    * half(255.0 / 219.0);
                if (dgpY < half(0.014)) {
                    half2 dgpC = abs(lowAChroma.sample(previewSampler, gp).rg - lowBChroma.sample(previewSampler, gp).rg)
                        * half(255.0 / 224.0);
                    if (max(dgpC.x, dgpC.y) < half(0.014)
                        && previewHasStaticContrastAnchor(lowA, lowAChroma, lowB, lowBChroma, gp, lowStep, chromaStaticAnchor)) {
                        nearStaticHUD = true;
                        break;
                    }
                }
            }
            if (nearStaticHUD) {
                float2 bgDUV = bgV * motionScale.xy;
                float2 bgUVA = uv + t * bgDUV;
                float2 bgUVB = uv - (1.0f - t) * bgDUV;
                if ((!motionOOBGuard || (previewUVInBounds(bgUVA) && previewUVInBounds(bgUVB)))) {
                    half occAY = abs(lowA.sample(previewSampler, bgUVA).r - lowB.sample(previewSampler, bgUVA).r)
                        * half(255.0 / 219.0);
                    half2 occAC = abs(lowAChroma.sample(previewSampler, bgUVA).rg - lowBChroma.sample(previewSampler, bgUVA).rg)
                        * half(255.0 / 224.0);
                    bool staticAtA = occAY < half(0.014) && max(occAC.x, occAC.y) < half(0.014)
                        && previewHasStaticContrastAnchor(lowA, lowAChroma, lowB, lowBChroma, bgUVA, lowStep, chromaStaticAnchor);
                    half occBY = abs(lowA.sample(previewSampler, bgUVB).r - lowB.sample(previewSampler, bgUVB).r)
                        * half(255.0 / 219.0);
                    half2 occBC = abs(lowAChroma.sample(previewSampler, bgUVB).rg - lowBChroma.sample(previewSampler, bgUVB).rg)
                        * half(255.0 / 224.0);
                    bool staticAtB = occBY < half(0.014) && max(occBC.x, occBC.y) < half(0.014)
                        && previewHasStaticContrastAnchor(lowA, lowAChroma, lowB, lowBChroma, bgUVB, lowStep, chromaStaticAnchor);
                    float bgTol = max(4.0f, 0.35f * bestBgMag);
                    if (staticAtA && !staticAtB) {
                        half2 rawAtB = motion.sample(previewNearestSampler, bgUVB * mvUVScale).rg;
                        float2 vAtB = float2(rawAtB);
                        bool bgOK = occBY >= half(0.025) || max(occBC.x, occBC.y) >= half(0.025)
                            || (previewIsFiniteMotion(rawAtB, vAtB, safeFinite)
                                && (length(vAtB - bgV) <= bgTol
                                    || (length(vAtB) < 0.25f
                                        && !previewHasStaticContrastAnchor(
                                            lowA, lowAChroma, lowB, lowBChroma, bgUVB, lowStep, chromaStaticAnchor))));
                        if (bgOK) {
                            hudDisoccluded = true;
                            bestDUV = bgDUV;
                            bestV = bgV;
                            finalUVA = bgUVA;
                            finalUVB = bgUVB;
                            wA = half(0.0);
                            wB = half(1.0);
                        }
                    } else if (staticAtB && !staticAtA) {
                        half2 rawAtA = previewHasForwardMotion
                            ? forwardMotion.sample(previewNearestSampler, bgUVA * fwdMVUVScale).rg
                            : motion.sample(previewNearestSampler, bgUVA * mvUVScale).rg;
                        float2 vAtA = previewHasForwardMotion ? -float2(rawAtA) * fwdScale : float2(rawAtA);
                        bool bgOK = occAY >= half(0.025) || max(occAC.x, occAC.y) >= half(0.025)
                            || (previewIsFiniteMotion(rawAtA, vAtA, safeFinite)
                                && (length(vAtA - bgV) <= bgTol
                                    || (length(vAtA) < 0.25f
                                        && !previewHasStaticContrastAnchor(
                                            lowA, lowAChroma, lowB, lowBChroma, bgUVA, lowStep, chromaStaticAnchor))));
                        if (bgOK) {
                            hudDisoccluded = true;
                            bestDUV = bgDUV;
                            bestV = bgV;
                            finalUVA = bgUVA;
                            finalUVB = bgUVB;
                            wA = half(1.0);
                            wB = half(0.0);
                        }
                    }
                }
            }
        }
    }
    bool strictFBFailed = false;
    bool fbBwdValidOK = false;
    if (!hudDisoccluded && previewHasForwardMotion && (wA + wB > half(0.02))) {
        half2 rawAB = forwardMotion.sample(previewNearestSampler, finalUVA * fwdMVUVScale).rg;
        half2 rawBA = motion.sample(previewNearestSampler, finalUVB * mvUVScale).rg;
        float2 vABatA = float2(rawAB) * fwdScale;
        float2 vBAatB = float2(rawBA);
        float bestMag = length(bestV);
        float fbThresh = max(2.5f, 0.25f * bestMag);
        bool validAB = previewIsFiniteMotion(rawAB, vABatA, safeFinite) && (!motionOOBGuard || previewUVInBounds(finalUVA));
        bool validBA = previewIsFiniteMotion(rawBA, vBAatB, safeFinite) && (!motionOOBGuard || previewUVInBounds(finalUVB));
        float fbA = validAB ? length(vABatA + bestV) : 0.0f;
        float fbB = validBA ? length(vBAatB - bestV) : 0.0f;
        fbBwdValidOK = validBA && fbB <= max(3.5f, 0.30f * bestMag);
        bool asymmetricA = validAB && bestErrA > bestErrB + half(0.005);
        bool asymmetricB = validBA && bestErrB > bestErrA + half(0.005);
        if (asymmetricA && fbA > fbThresh) {
            wA *= half(1.0f - smoothstep(fbThresh, fbThresh * 2.0f, fbA));
        }
        if (asymmetricB && fbB > fbThresh) {
            wB *= half(1.0f - smoothstep(fbThresh, fbThresh * 2.0f, fbB));
        }
        if (strictFB && validAB && validBA) {
            float strictThresh = max(3.0f, 0.28f * bestMag);
            float fbMin = min(fbA, fbB);
            if (fbMin > strictThresh) {
                strictFBFailed = true;
                half bilateralDecay = half(1.0f - smoothstep(strictThresh, strictThresh * 2.0f, fbMin));
                wA *= bilateralDecay;
                wB *= bilateralDecay;
            }
        }
    }
    bool bilateralRescued = false;
    if (!previewSampleMid && hd1080SharpnessRescue && !hudDisoccluded && !lowStatic && !strictFBFailed
        && min(wA, wB) < half(0.90) && (cachedBiLowValid || bestScore >= half(0.020))) {
        // Scale-consistent (1056p vs 1056p, Burt & Adelson 1983) VT sharpness-collapse &
        // fast-icon bilateral rescue, with early-outs on already-sharp pixels, MV deduplication, and
        // deferred static HUD anchor check to keep GPU L2 contention with VT near zero.
        float2 candV = bestV;
        float2 candDUV = bestDUV;
        bool usedBiSearch = false;
        bool reuseCachedLow = cachedBiLowValid;
        if (bestScore >= half(0.065)) {
            half bestBiLow = cachedBiLowValid ? cachedBiLowErr : half(1.0);
            float2 bestBiCand = (abs(bestV.x) >= 0.25f || abs(bestV.y) >= 0.25f) ? bestV : float2(0.0f);
            if (!cachedBiLowValid && (abs(bestV.x) >= 0.25f || abs(bestV.y) >= 0.25f)) {
                half e0, y0, c0, l0;
                if (previewBilateralPatchEval(
                    lowA, lowAChroma, lowB, lowBChroma, uv, bestDUV, t, lowStep, motionOOBGuard,
                    e0, y0, c0, l0)) {
                    bestBiLow = e0;
                }
            }
            float2 seenV[7];
            int seenCount = 0;
            if (abs(bestV.x) >= 0.25f || abs(bestV.y) >= 0.25f) {
                seenV[seenCount++] = bestV;
            }
            for (int p = 0; p < 7; ++p) {
                half2 rV;
                float2 fV;
                if (p == 0) { rV = centerRaw; fV = centerV; }
                else if (p < 6) {
                    rV = motion.sample(previewNearestSampler, mvUV + probeOffsets[p] * gridStep).rg;
                    fV = float2(rV);
                } else if (previewHasForwardMotion) {
                    rV = centerFwdRaw; fV = centerFwdV;
                } else { continue; }
                if (!previewIsFiniteMotion(rV, fV, safeFinite)) continue;
                float mag = length(fV);
                if (mag < 2.0f || mag > 56.0f) continue;
                bool dup = false;
                for (int s = 0; s < seenCount; ++s) {
                    if (abs(fV.x - seenV[s].x) < 0.25f && abs(fV.y - seenV[s].y) < 0.25f) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;
                if (seenCount < 7) seenV[seenCount++] = fV;
                half eP, yP, cP, lP;
                if (previewBilateralPatchEval(
                    lowA, lowAChroma, lowB, lowBChroma, uv, fV * motionScale.xy, t, lowStep, motionOOBGuard,
                    eP, yP, cP, lP) && eP < bestBiLow - half(0.010)) {
                    bestBiLow = eP;
                    bestBiCand = fV;
                    usedBiSearch = true;
                    if (bestBiLow < half(0.010)) break;
                }
            }
            if (usedBiSearch && bestBiLow < half(0.020)) {
                float2 rv = bestBiCand;
                (void)previewLKStep(lowA, lowB, uv, motionScale.xy, t, motionOOBGuard, 1.5f, rv);
                (void)previewLKStep(fullA, fullB, uv, motionScale.xy, t, motionOOBGuard, 2.0f, rv);
                float2 dTot = rv - bestBiCand;
                if (length(dTot) > 2.25f) rv = bestBiCand + normalize(dTot) * 2.25f;
                candV = rv;
                candDUV = rv * motionScale.xy;
                reuseCachedLow = false;
            } else {
                usedBiSearch = false;
            }
        }
        float candMag = length(candV);
        if (candMag >= 0.25f && candMag <= 56.0f) {
            float2 candUVA = uv + t * candDUV;
            float2 candUVB = uv - (1.0f - t) * candDUV;
            bool inSafeBounds = !motionOOBGuard
                || (all(candUVA >= lowStep) && all(candUVA <= 1.0f - lowStep)
                    && all(candUVB >= lowStep) && all(candUVB <= 1.0f - lowStep));
            if (inSafeBounds) {
                float cohTol = max(3.5f, 0.30f * candMag);
                bool mvCoherent = !usedBiSearch && fbBwdValidOK;
                if (!mvCoherent) {
                    half2 rawBA = motion.sample(previewNearestSampler, candUVB * mvUVScale).rg;
                    float2 vBA = float2(rawBA);
                    mvCoherent = previewIsFiniteMotion(rawBA, vBA, safeFinite) && length(vBA - candV) <= cohTol;
                }
                if (!mvCoherent && usedBiSearch) {
                    int support = 0;
                    for (int p = 0; p < 6; ++p) {
                        half2 rN = (p == 0) ? centerRaw : motion.sample(previewNearestSampler, mvUV + probeOffsets[p] * gridStep).rg;
                        float2 fN = float2(rN);
                        if (previewIsFiniteMotion(rN, fN, safeFinite) && length(fN - candV) <= cohTol) {
                            support += 1;
                        }
                    }
                    mvCoherent = support >= 2;
                }
                if (mvCoherent) {
                    half eBi = cachedBiLowErr, biY = cachedBiLowY, biCon = cachedBiLowCon, biLap = cachedBiLowLap;
                    bool evalOK = reuseCachedLow || previewBilateralPatchEval(
                        lowA, lowAChroma, lowB, lowBChroma, uv, candDUV, t, lowStep, motionOOBGuard,
                        eBi, biY, biCon, biLap);
                    if (evalOK && eBi < half(0.024)) {
                        half midY0 = saturate(previewNv12Luma(m0));
                        half midY1 = saturate(previewNv12Luma(m1));
                        half midY2 = saturate(previewNv12Luma(m2));
                        half midY3 = saturate(previewNv12Luma(m3));
                        half midY4 = saturate(previewNv12Luma(m4));
                        half midCon = max(max(midY0, max(midY1, midY2)), max(midY3, midY4))
                            - min(min(midY0, min(midY1, midY2)), min(midY3, midY4));
                        half midLap = abs(fma(half(4.0), midY0, -(midY1 + midY2 + midY3 + midY4)));
                        half wStroke = smoothstep(half(0.014), half(0.044), biLap - midLap)
                            * smoothstep(half(0.026), half(0.065), biLap);
                        half wCon = smoothstep(half(0.032), half(0.088), biCon - midCon)
                            * smoothstep(half(0.10), half(0.22), biCon);
                        half trigger = usedBiSearch
                            ? (max(wStroke, wCon) * smoothstep(half(0.10), half(0.18), biCon))
                            : max(wStroke, wCon);
                        if (trigger > half(0.15)) {
                            // 3-tap chroma agreement + deferred static HUD stroke guard only on rescue candidates.
                            half2 cEnd0 = abs(lowAChroma.sample(previewSampler, candUVA).rg
                                            - lowBChroma.sample(previewSampler, candUVB).rg);
                            half2 cEnd1 = abs(lowAChroma.sample(previewSampler, candUVA + float2(lowStep.x, 0.0f)).rg
                                            - lowBChroma.sample(previewSampler, candUVB + float2(lowStep.x, 0.0f)).rg);
                            half2 cEnd2 = abs(lowAChroma.sample(previewSampler, candUVA + float2(0.0f, lowStep.y)).rg
                                            - lowBChroma.sample(previewSampler, candUVB + float2(0.0f, lowStep.y)).rg);
                            half2 cEndAvg = (cEnd0 + cEnd1 + cEnd2) * half(255.0 / (224.0 * 3.0));
                            half totalBiErr = max(eBi, max(cEndAvg.x, cEndAvg.y));
                            half rescueW = previewReverseSmoothstep(half(0.024), half(0.008), totalBiErr) * trigger;
                            if (rescueW > max(half(0.15), min(wA, wB) * half(0.85))) {
                                half cAY = saturate(previewNv12Luma(lowA.sample(previewSampler, uv).r));
                                half cBY = saturate(previewNv12Luma(lowB.sample(previewSampler, uv).r));
                                bool onStaticHUDStroke = abs(cAY - cBY) < half(0.015)
                                    && previewHasStaticContrastAnchor(
                                        lowA, lowAChroma, lowB, lowBChroma, uv, lowStep, chromaStaticAnchor);
                                if (!onStaticHUDStroke) {
                                    bilateralRescued = true;
                                    bestV = candV;
                                    bestDUV = candDUV;
                                    finalUVA = candUVA;
                                    finalUVB = candUVB;
                                    wA = rescueW;
                                    wB = rescueW;
                                }
                            }
                        }
                    }
                }
            }
        }
    } else if (previewSampleMid && bilateralFlowRescue && !hudDisoccluded) {
        float motionWidth = 1.0f / max(motionScale.x, 1e-6f);
        float scaleFactor = motionWidth / 1920.0f;
        float maxRescueMag = 36.0f * scaleFactor;
        float fastCenterThresh = 48.0f * scaleFactor;
        float minFastCenterMag = 7.5f * scaleFactor;
        float centerMag = centerFinite ? length(centerV) : 0.0f;
        half midY = saturate(previewNv12Luma(m0));
        bool allowStaticSelfOverlap = false;
        if (lowStatic && centerFinite && centerMag >= 1.5f * scaleFactor && centerMag <= maxRescueMag) {
            half la0 = saturate(previewNv12Luma(lowA.sample(previewSampler, uv).r));
            allowStaticSelfOverlap = abs(la0 - midY) >= half(0.06);
        }
        if (!lowStatic || allowStaticSelfOverlap) {
        bool centerFwdFinite = previewHasForwardMotion && previewIsFiniteMotion(centerFwdRaw, centerFwdV, safeFinite);
        float cfwdMag = centerFwdFinite ? length(centerFwdV) : 0.0f;
        bool fastCenter = (centerMag > fastCenterThresh) || (cfwdMag > fastCenterThresh);
        float2 localCands[6];
        int localCount = 0;
        bool hasSlowCenter = centerMag < 0.5f;
        for (int p = 0; p < 6; ++p) {
            half2 rV = (p == 0) ? centerRaw : motion.sample(previewNearestSampler, mvUV + probeOffsets[p] * gridStep).rg;
            float2 fv = (p == 0) ? centerV : float2(rV);
            if (!previewIsFiniteMotion(rV, fv, safeFinite)) continue;
            float m = length(fv);
            if (m < 0.5f || m > maxRescueMag) continue;
            bool dup = false;
            for (int q = 0; q < localCount; ++q) {
                if (abs(fv.x - localCands[q].x) < 0.25f && abs(fv.y - localCands[q].y) < 0.25f) {
                    dup = true;
                    break;
                }
            }
            if (!dup) { localCands[localCount++] = fv; }
        }
        if (localCount > 0) {
            // Multi-scale Laplacian Pyramid band energy on already-resident lowMid 5-tap stencil
            // (Burt & Adelson, IEEE Trans. Comm. 1983): zero extra texture fetches.
            half midY1 = saturate(previewNv12Luma(m1));
            half midY2 = saturate(previewNv12Luma(m2));
            half midY3 = saturate(previewNv12Luma(m3));
            half midY4 = saturate(previewNv12Luma(m4));
            half midCon = max(max(midY, max(midY1, midY2)), max(midY3, midY4))
                - min(min(midY, min(midY1, midY2)), min(midY3, midY4));
            half midLap = abs(fma(half(4.0), midY, -(midY1 + midY2 + midY3 + midY4)));
            half cAY = saturate(previewNv12Luma(lowA.sample(previewSampler, uv).r));
            half cBY = saturate(previewNv12Luma(lowB.sample(previewSampler, uv).r));
            bool onStaticHUDStroke = abs(cAY - cBY) < half(0.015)
                && previewHasStaticContrastAnchor(
                    lowA, lowAChroma, lowB, lowBChroma, uv, lowStep, chromaStaticAnchor);
            half statErr = half(1.0), statBiY = half(0.0), statCon = half(0.0), statLap = half(0.0);
            if (!onStaticHUDStroke) {
                previewBilateralPatchEval(
                    lowA, lowAChroma, lowB, lowBChroma, uv, float2(0.0f), t, lowStep, false,
                    statErr, statBiY, statCon, statLap);
            }
            bool strictlyStatic = onStaticHUDStroke || ((statErr < half(0.012)) && hasSlowCenter);
            if (!strictlyStatic) {
                half statMidErr = abs(statBiY - midY);
                half bestBiScore = half(1e4);
                half bestBiErr = half(1.0);
                half bestBiCon = half(0.0);
                half bestBiLap = half(0.0);
                half bestBiMidErr = half(0.0);
                float2 bestBiV = float2(0.0f);
                bool hasBiCand = false;
                for (int p = 0; p < localCount; ++p) {
                    float2 fv = localCands[p];
                    float m = length(fv);
                    if (fastCenter && m < minFastCenterMag) continue;
                    float2 dUV = fv * motionScale.xy;
                    float2 uvB = uv - (1.0f - t) * dUV;
                    if (motionOOBGuard && !previewUVInBounds(uvB)) continue;
                    half2 rawB = motion.sample(previewNearestSampler, uvB * mvUVScale).rg;
                    float2 vAtB = float2(rawB);
                    float consistencyTol = max(5.0f * scaleFactor, 0.35f * m);
                    if (!previewIsFiniteMotion(rawB, vAtB, safeFinite)
                        || length(vAtB - fv) > consistencyTol) {
                        continue;
                    }
                    // Global forward-backward consistency (Sundaram ECCV 2010 / Meister AAAI 2018):
                    // rejects contradictory occlusion macroblocks even against flat untextured skies.
                    if (centerFwdFinite && cfwdMag <= fastCenterThresh) {
                        float fbCenterTol = max(6.0f * scaleFactor, 0.45f * m);
                        if (length(fv - centerFwdV) > fbCenterTol) {
                            float2 uvA = uv + t * dUV;
                            if (motionOOBGuard && !previewUVInBounds(uvA)) continue;
                            half2 rawFA = forwardMotion.sample(previewNearestSampler, uvA * fwdMVUVScale).rg;
                            float2 vFA = -float2(rawFA) * fwdScale;
                            float fbATol = max(5.0f * scaleFactor, 0.35f * m);
                            if (!previewIsFiniteMotion(rawFA, vFA, safeFinite)
                                || length(vFA) > fastCenterThresh
                                || length(fv - vFA) > fbATol) {
                                continue;
                            }
                        }
                    }
                    half pErr = half(1.0), biY = half(0.0), pCon = half(0.0), pLap = half(0.0);
                    if (!previewBilateralPatchEval(
                        lowA, lowAChroma, lowB, lowBChroma, uv, dUV, t, lowStep, motionOOBGuard,
                        pErr, biY, pCon, pLap)) {
                        continue;
                    }
                    if (fastCenter && pCon < half(0.18)) continue;
                    if (m > 18.0f * scaleFactor && pCon < half(0.14)) {
                        float2 uvA = uv + t * dUV;
                        if (motionOOBGuard && !previewUVInBounds(uvA)) continue;
                        half2 rawA = motion.sample(previewNearestSampler, uvA * mvUVScale).rg;
                        float2 vAtA = float2(rawA);
                        if (!previewIsFiniteMotion(rawA, vAtA, safeFinite)
                            || length(vAtA - fv) > consistencyTol) {
                            continue;
                        }
                    }
                    half biMidErr = abs(biY - midY);
                    bool beatsStaticMid = biMidErr + half(0.06) < statMidErr;
                    if (!beatsStaticMid && statErr < half(0.015) && statErr < pErr + half(0.005)) continue;
                    half sc = pErr + half(0.12) * biMidErr;
                    if (sc < bestBiScore) {
                        bestBiScore = sc;
                        bestBiErr = pErr;
                        bestBiCon = pCon;
                        bestBiLap = pLap;
                        bestBiMidErr = biMidErr;
                        bestBiV = fv;
                        hasBiCand = true;
                    }
                }
                if (hasBiCand && bestBiErr > half(0.008)) {
                    const float diamondSteps[3] = { 2.0f, 1.0f, 0.5f };
                    const float2 diamondDirs[4] = {
                        float2(1.0f, 0.0f), float2(-1.0f, 0.0f), float2(0.0f, 1.0f), float2(0.0f, -1.0f)
                    };
                    for (int s = 0; s < 3; ++s) {
                        float stepPx = diamondSteps[s] * scaleFactor;
                        float2 baseV = bestBiV;
                        for (int d = 0; d < 4; ++d) {
                            float2 tv = baseV + diamondDirs[d] * stepPx;
                            float tm = length(tv);
                            if (tm < 0.25f * scaleFactor || tm > maxRescueMag) continue;
                            if (fastCenter && tm < minFastCenterMag) continue;
                            float2 dUV = tv * motionScale.xy;
                            half pErr = half(1.0), biY = half(0.0), pCon = half(0.0), pLap = half(0.0);
                            if (!previewBilateralPatchEval(
                                lowA, lowAChroma, lowB, lowBChroma, uv, dUV, t, lowStep, motionOOBGuard,
                                pErr, biY, pCon, pLap)) {
                                continue;
                            }
                            if (fastCenter && pCon < half(0.18)) continue;
                            half biMidErr = abs(biY - midY);
                            bool beatsStaticMid = biMidErr + half(0.06) < statMidErr;
                            if (!beatsStaticMid && statErr < half(0.015) && statErr < pErr + half(0.005)) continue;
                            half sc = pErr + half(0.08) * biMidErr;
                            if (sc < bestBiScore) {
                                bestBiScore = sc;
                                bestBiErr = pErr;
                                bestBiCon = pCon;
                                bestBiLap = pLap;
                                bestBiMidErr = biMidErr;
                                bestBiV = tv;
                            }
                        }
                        if (bestBiErr <= half(0.008)) break;
                    }
                }
                if (hasBiCand && length(bestBiV) >= 0.25f * scaleFactor && bestBiErr < half(0.036)) {
                    // Smooth multi-scale sharpness-collapse weight (Burt & Adelson 1983):
                    // only replaces 720p VT where high-frequency Laplacian/contrast (or vanished flat
                    // rigid badge interior) genuinely collapsed, keeping smooth organic contours intact.
                    half wLap = smoothstep(half(0.015), half(0.045), bestBiLap - midLap)
                        * smoothstep(half(0.025), half(0.060), bestBiLap);
                    half wCon = smoothstep(half(0.035), half(0.090), bestBiCon - midCon)
                        * smoothstep(half(0.11), half(0.22), bestBiCon);
                    half wInt = fastCenter ? half(0.0)
                        : smoothstep(half(0.06), half(0.12), bestBiMidErr)
                            * previewReverseSmoothstep(half(0.025), half(0.010), midCon)
                            * previewReverseSmoothstep(half(0.012), half(0.005), bestBiErr);
                    half wCollapse = max(max(wLap, wCon), wInt);
                    half rescueW = previewReverseSmoothstep(half(0.036), half(0.014), bestBiErr) * wCollapse;
                    if (rescueW > half(0.05)) {
                        bilateralRescued = true;
                        bestV = bestBiV;
                        bestDUV = bestBiV * motionScale.xy;
                        finalUVA = uv + t * bestDUV;
                        finalUVB = uv - (1.0f - t) * bestDUV;
                        wA = rescueW;
                        wB = rescueW;
                    }
                }
            }
        }
        }
    }
    float2 clampedDUV = clamp(bestDUV, float2(-2.0f), float2(2.0f));
    half packedW = bilateralRescued ? (wB + half(4.0)) : (hudDisoccluded ? (wB + half(2.0)) : wB);
    detailOut.write(
        half4(half(clampedDUV.x), half(clampedDUV.y), lowStatic ? (wA + half(2.0)) : wA, packedW),
        gid);
}
// Fused single-pass hybrid midpoint decode directly to 10-bit/8-bit preview drawable,
// eliminating the 12.4 MB 4K 420v intermediate round-trip and its 8-bit quantization loss.
// Neutralizes Apple VTLowLatencyFrameInterpolation's vertical clamp-to-zero border padding on non-16-aligned
// 420v heights (e.g. 1920x1080), where out-of-bounds vertical taps scale raw NV12 (Y, Cb, Cr) by s in (0, 1)
// and produce bright green Cb/Cr->0 strips and dark Y->0 smudges along the top/bottom border rows.
static inline half previewVTVerticalBorderGuard(
    texture2d<half, access::sample> lowATex,
    texture2d<half, access::sample> lowAChroma,
    texture2d<half, access::sample> lowBTex,
    texture2d<half, access::sample> lowBChroma,
    texture2d<half, access::sample> lowMidTex,
    float2 uv,
    float2 lowChromaOffset,
    half tHalf,
    thread half &midY,
    thread half2 &midUV
) {
    uint lowH = lowMidTex.get_height();
    if ((lowH & 15u) == 0u) return half(0.0);
    // Apple VT operates on the full physical lowMidTex buffer (VTFrameProcessorFrame carries no contentRect),
    // so vertical clamp-to-zero padding occurs strictly at physical uv.y in {0, 1}, matching HybridShaders.metal.
    float lowEdgePx = min(uv.y, 1.0f - uv.y) * float(lowH);
    if (lowEdgePx >= 16.0f) return half(0.0);

    float inDir = uv.y < 0.5f ? 1.0f : -1.0f;
    float cStepY = 2.0f / float(lowH);
    float2 uvIn = clamp(uv + float2(0.0f, inDir * 2.0f * cStepY), float2(0.0f), float2(1.0f));

    half2 cA0 = lowAChroma.sample(previewSampler, uv + lowChromaOffset).rg;
    half2 cB0 = lowBChroma.sample(previewSampler, uv + lowChromaOffset).rg;
    half2 cA1 = lowAChroma.sample(previewSampler, uvIn + lowChromaOffset).rg;
    half2 cB1 = lowBChroma.sample(previewSampler, uvIn + lowChromaOffset).rg;
    half2 cFloor = min(min(cA0, cB0), min(cA1, cB1));

    // Lockstep scaling toward (0, 0): both Cb and Cr drop below cFloor by the same factor s < 1.
    // Require >1.25 LSB absolute drop in both channels so 8-bit rounding noise never triggers,
    // while ramping to 1.0 by 2.8% drop so residual green excess stays <= 3/255 (~1 LSB).
    half2 dropAbs = max(half2(0.0), cFloor - midUV);
    half minDropAbs = min(dropAbs.x, dropAbs.y);
    half2 ratio = midUV / max(cFloor, half2(0.06));
    half minDropFrac = min(half(1.0) - ratio.x, half(1.0) - ratio.y);
    half ratioGap = abs(ratio.x - ratio.y);
    half lockstepGate = half(1.0) - smoothstep(half(0.20), half(0.38), ratioGap);
    half borderFade = half(1.0) - smoothstep(half(12.0), half(16.0), half(lowEdgePx));
    half dropGate = smoothstep(half(1.25 / 255.0), half(2.8 / 255.0), minDropAbs)
        * smoothstep(half(0.008), half(0.024), minDropFrac);
    half corruptW = dropGate * lockstepGate * borderFade;
    if (corruptW <= half(0.001)) return half(0.0);

    midUV = mix(midUV, mix(cA0, cB0, tHalf), corruptW);

    half yA0 = saturate(previewNv12Luma(lowATex.sample(previewSampler, uv).r));
    half yB0 = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uv).r));
    half yA1 = saturate(previewNv12Luma(lowATex.sample(previewSampler, uvIn).r));
    half yB1 = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uvIn).r));
    half yFloor = min(min(yA0, yB0), min(yA1, yB1));
    if (midY < yFloor) {
        half yDropW = smoothstep(half(0.008), half(0.045), yFloor - midY) * corruptW;
        midY = mix(midY, mix(yA0, yB0, tHalf), yDropW);
    }
    return corruptW;
}
fragment half4 previewHybridFragment(
    PreviewVertex in [[stage_in]],
    texture2d<half, access::sample> aTex [[texture(0)]],
    texture2d<half, access::sample> aChroma [[texture(1)]],
    texture2d<half, access::sample> bTex [[texture(2)]],
    texture2d<half, access::sample> bChroma [[texture(3)]],
    texture2d<half, access::sample> lowATex [[texture(4)]],
    texture2d<half, access::sample> lowAChroma [[texture(5)]],
    texture2d<half, access::sample> lowBTex [[texture(6)]],
    texture2d<half, access::sample> lowBChroma [[texture(7)]],
    texture2d<half, access::sample> lowMidTex [[texture(8)]],
    texture2d<half, access::sample> lowMidChroma [[texture(9)]],
    texture2d<half, access::sample> motionDetail [[texture(10), function_constant(previewHasMotion)]],
    texture2d<half, access::sample> anchorMap [[texture(11), function_constant(previewHasAnchorMap)]],
    constant HybridPreviewUniforms &u [[buffer(0)]]
) {
    float2 px = in.position.xy;
    SourceUniforms src = u.primary;
    if (px.x < src.fitRect.x || px.x >= src.fitMax.x || px.y < src.fitRect.y || px.y >= src.fitMax.y) {
        return half4(half3(0.0h), half(1.0));
    }
    uint postFlags = uint(u.post.y + 0.5f);
    bool bilateralChroma = previewUseSpec ? previewSpecBilateralChroma : ((postFlags & 1u) != 0u);
    bool hdr10Deband = previewUseSpec ? previewSpecHDR10Deband : ((postFlags & 2u) != 0u);
    bool preDetailHDRDeband = previewUseSpec ? previewSpecPreDetailHDRDeband : ((postFlags & 4u) != 0u);
    bool full2LSBDither = previewUseSpec ? previewSpecFull2LSBDither : ((postFlags & 8u) != 0u);
    if ((!previewUseSpec || previewSpecCompare) && u.split.x > 0.5f && px.x < u.split.y) {
        bool shaderGatherOpt = previewUseSpec ? previewSpecShaderGatherOpt : ((postFlags & 16u) != 0u);
        half3 orig = sampleSourcePreFinalize(aTex, aChroma, src, px, bilateralChroma, hdr10Deband, shaderGatherOpt);
        if ((!previewUseSpec || previewSpecHasRCAS) && u.post.x > 0.001f) {
            bool rcasBilateral = shaderGatherOpt ? false : bilateralChroma;
            bool rcasDeband = shaderGatherOpt ? false : hdr10Deband;
            half3 n = sampleSourcePreFinalize(aTex, aChroma, src, px + float2(0.0f, -1.0f), rcasBilateral, rcasDeband, shaderGatherOpt);
            half3 s = sampleSourcePreFinalize(aTex, aChroma, src, px + float2(0.0f, 1.0f), rcasBilateral, rcasDeband, shaderGatherOpt);
            half3 e = sampleSourcePreFinalize(aTex, aChroma, src, px + float2(1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt);
            half3 w = sampleSourcePreFinalize(aTex, aChroma, src, px + float2(-1.0f, 0.0f), rcasBilateral, rcasDeband, shaderGatherOpt);
            orig = previewApplyRCAS(orig, n, s, e, w, half(u.post.x), src.flags.x > 1.5f || src.flags.x < -0.5f);
        }
        orig = finalizePreviewColor(orig, previewUseSpec ? float(previewSpecColorMode) : src.flags.y);
        if ((!previewUseSpec || previewSpecDitherEnabled) && u.split.z > 0.0f) {
            orig = saturate(orig + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
        }
        return half4(orig, half(1.0));
    }
    float2 normalized = (px - src.fitRect.xy) * src.fitRect.zw;
    float2 uv = clamp(fma(normalized, src.uvRect.zw, src.uvRect.xy), src.clampRect.xy, src.clampRect.zw);
    uint hdrMode = previewUseSpec ? previewSpecHDRMode : (src.flags.x > 1.5f ? uint(src.flags.x - 0.5f) : 0u);
    float colorMode = previewUseSpec ? float(previewSpecColorMode) : src.flags.y;
    uint qualityFlags = uint(u.weights.w + 0.5f);
    bool edgeRefine = previewUseSpec ? previewSpecEdgeRefine : ((qualityFlags & 1u) != 0u);
    bool hudDehalo = previewUseSpec ? previewSpecHudDehalo : ((qualityFlags & 4u) != 0u);
    bool spatialMovingDetail = (previewUseSpec ? previewSpecSpatialMovingDetail : ((qualityFlags & 8u) != 0u)) && previewHasMotion;
    bool iconEnvelope = previewUseSpec ? previewSpecIconEnvelope : ((qualityFlags & 16u) != 0u);
    bool adaptiveCAS = previewUseSpec ? previewSpecAdaptiveCAS : ((qualityFlags & 32u) != 0u);
    bool identityLow = previewUseSpec ? previewSpecIdentityLow : ((qualityFlags & 64u) != 0u);
    bool motionOOBGuard = previewUseSpec ? previewSpecMotionOOBGuard : ((qualityFlags & 256u) != 0u);
    bool shaderGatherOpt = previewUseSpec ? previewSpecShaderGatherOpt : ((qualityFlags & 512u) != 0u);
    bool staticContourGuard = previewUseSpec ? previewSpecStaticContourGuard : ((qualityFlags & 1024u) != 0u);
    bool haloSuppress = previewUseSpec ? previewSpecHaloSuppress : ((qualityFlags & 2048u) != 0u);
    bool bilateralFlowRescue = previewUseSpec ? previewSpecBilateralFlowRescue : ((qualityFlags & 4096u) != 0u);
    bool vtBorderGuard = previewUseSpec ? previewSpecVTBorderGuard : ((qualityFlags & 8192u) != 0u);
    bool chromaStaticAnchor = (qualityFlags & 32768u) != 0u;
    half4 md = half4(0.0);
    bool lowStatic = false;
    bool bilateralRescue = false;
    bool hudDisocc = false;
    if (previewHasMotion) {
        md = motionDetail.sample(previewNearestSampler, uv);
        lowStatic = md.z >= half(1.5);
        if (lowStatic) md.z -= half(2.0);
        bilateralRescue = md.w >= half(3.5);
        if (bilateralRescue) md.w -= half(4.0);
        hudDisocc = !bilateralRescue && md.w >= half(1.5);
        if (hudDisocc) md.w -= half(2.0);
    } else if (u.weights.y > 0.5f) {
        half3 la = previewLowBlur(lowATex, lowAChroma, uv, hdrMode);
        half3 lb = previewLowBlur(lowBTex, lowBChroma, uv, hdrMode);
        lowStatic = length(la - lb) < half(0.012);
    }
    float t = u.weights.x;
    half tHalf = half(t);
    float2 lowChromaOffset = identityLow ? 0.5f * (u.offsets.xy + u.offsets.zw) : float2(0.0f);
    half rcasStrength = (!previewUseSpec || previewSpecHasRCAS) ? half(u.post.x) : half(0.0);
    float2 pxUVStep = src.fitRect.zw * src.uvRect.zw;
    half pairedConfidence = spatialMovingDetail
        ? smoothstep(half(0.05), half(0.45), min(md.z, md.w)) : half(0.0);
    bool windowAA = previewUseSpec ? previewSpecWindowAA : (u.split.w > 0.5f && src.fitMax.z > 0.0f);
    float2 srcTexStep = 1.0f / float2(aTex.get_width(), aTex.get_height());
    bool preDebandActive = hdr10Deband && preDetailHDRDeband && hdrMode >= 1u && !windowAA;
    float srcPixelsPerOutPixel = windowAA ? (float(aTex.get_width()) * src.fitMax.z * 4.0f) : 1.0f;
    half detailScale = windowAA ? half(1.0f - smoothstep(1.0f, 2.0f, srcPixelsPerOutPixel)) : half(1.0);
    half staticW = half(0.0);
    half yA = half(0.0), yB = half(0.0);
    half2 caUV = half2(0.0), cbUV = half2(0.0);
    if (lowStatic) {
        sampleStaticPlane(aTex, aChroma, uv, u.offsets.xy, src, windowAA, false, yA, caUV);
        sampleStaticPlane(bTex, bChroma, uv, u.offsets.zw, src, windowAA, false, yB, cbUV);
        half dY = (yA - yB) * half(255.0 / 219.0);
        half2 dCbCr = (caUV - cbUV) * half(255.0 / 224.0);
        half dR, dG, dB;
        if (hdrMode >= 1u) {
            dR = dY + half(1.4746) * dCbCr.y;
            dG = dY + fma(half(-0.57135), dCbCr.y, half(-0.16455) * dCbCr.x);
            dB = dY + half(1.8814) * dCbCr.x;
        } else {
            dR = dY + half(1.5748) * dCbCr.y;
            dG = dY + fma(half(-0.468124), dCbCr.y, half(-0.187324) * dCbCr.x);
            dB = dY + half(1.8556) * dCbCr.x;
        }
        staticW = previewReverseSmoothstep(half(0.022), half(0.011), sqrt(dR * dR + dG * dG + dB * dB));
        if (iconEnvelope && !(staticContourGuard && previewHasMotion) && staticW > half(0.001)) {
            staticW *= half(1.0) - previewIconEnvelopeRelease(
                lowATex, lowAChroma, lowBTex, lowBChroma, lowMidTex, lowMidChroma, uv);
        }
        bool hasLocalStaticMotion = !previewHasMotion
            || md.z >= half(0.001) || md.w >= half(0.001)
            || abs(md.x) >= half(1e-4) || abs(md.y) >= half(1e-4)
            || abs(dY) >= half(0.004);
        if (staticContourGuard && hasLocalStaticMotion && staticW > half(0.001)) {
            staticW *= previewNativeStaticNeighborGate(aTex, bTex, uv, 2.0f * srcTexStep, src.clampRect);
        }
        if (staticW >= half(0.999) && pairedConfidence == half(0.0) && !bilateralRescue) {
            half debYA = yA;
            half debYB = yB;
            if (hdr10Deband && hdrMode >= 1u && !windowAA) {
                debYA = debandHDR10Luma(aTex, uv, px, src.clampRect, yA);
                debYB = debandHDR10Luma(bTex, uv, px, src.clampRect, yB);
            }
            half rawStaticY = mix(debYA, debYB, tHalf);
            half2 rawStaticUV = (bilateralChroma && !windowAA)
                ? sampleBilateralChroma(aTex, aChroma, uv, u.offsets.xy, rawStaticY, shaderGatherOpt)
                : mix(caUV, cbUV, tHalf);
            half yStatic = saturate(previewNv12Luma(rawStaticY));
            if ((!previewUseSpec || previewSpecHasRCAS) && rcasStrength > half(0.001)) {
                half yN = saturate(previewNv12Luma(mix(
                    aTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                    bTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                    tHalf)));
                half yS = saturate(previewNv12Luma(mix(
                    aTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                    bTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                    tHalf)));
                half yE = saturate(previewNv12Luma(mix(
                    aTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                    bTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                    tHalf)));
                half yW = saturate(previewNv12Luma(mix(
                    aTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                    bTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                    tHalf)));
                yStatic = previewApplyLumaRCAS(yStatic, yN, yS, yE, yW, rcasStrength);
            }
            half2 cbcrStatic = fma(rawStaticUV, half(255.0 / 224.0), half(-128.0 / 224.0));
            half3 rgb = finalizePreviewColor(decodeYCbCr(yStatic, cbcrStatic, hdrMode), colorMode);
            if ((!previewUseSpec || previewSpecDitherEnabled) && u.split.z > 0.0f) {
                rgb = saturate(rgb + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
            }
            return half4(rgb, half(1.0));
        }
    }
    half midY;
    half4 cachedMidQuad = half4(0.0);
    float2 cachedMidCenter = float2(0.0f);
    float2 cachedMidFrac = float2(0.0f);
    float2 cachedMidInvSize = float2(0.0f);
    if (windowAA && srcPixelsPerOutPixel > 2.0f) {
        float2 d = src.fitMax.zw;
        float2 uv0 = clamp(uv + float2(-d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv1 = clamp(uv + float2( d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv2 = clamp(uv + float2(-d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv3 = clamp(uv + float2( d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        half mLuma = (lowMidTex.sample(previewSampler, uv0).r
                    + lowMidTex.sample(previewSampler, uv1).r
                    + lowMidTex.sample(previewSampler, uv2).r
                    + lowMidTex.sample(previewSampler, uv3).r) * half(0.25);
        midY = saturate(previewNv12Luma(mLuma));
    } else {
        bool identityOutputMatch = shaderGatherOpt && identityLow
            && abs(pxUVStep.x * float(lowMidTex.get_width()) - 1.0f) < 1e-3f
            && abs(pxUVStep.y * float(lowMidTex.get_height()) - 1.0f) < 1e-3f;
        half midRaw = identityOutputMatch
            ? lowMidTex.sample(previewSampler, uv).r
            : half(previewCatmullRomQuad(
                lowMidTex, uv, edgeRefine, shaderGatherOpt,
                cachedMidQuad, cachedMidCenter, cachedMidFrac, cachedMidInvSize));
        if (preDebandActive) {
            midRaw = debandHDR10LumaWithStep(lowMidTex, uv, px, src.clampRect, srcTexStep, midRaw, true);
        }
        midY = saturate(previewNv12Luma(midRaw));
    }
    half midRawY = clamp(fma(midY, half(219.0 / 255.0), half(16.0 / 255.0)), half(16.0 / 255.0), half(235.0 / 255.0));
    half2 midUV = bilateralChroma
        ? sampleBilateralChroma(lowMidTex, lowMidChroma, uv, lowChromaOffset, midRawY, shaderGatherOpt)
        : lowMidChroma.sample(previewSampler, uv + lowChromaOffset).rg;
    half vtBorderCorruptW = vtBorderGuard
        ? previewVTVerticalBorderGuard(
            lowATex, lowAChroma, lowBTex, lowBChroma, lowMidTex, uv, lowChromaOffset, tHalf, midY, midUV)
        : half(0.0);
    half y = midY;
    half alignedY = midY;
    half alignedWeight = half(0.0);
    half2 outChroma = midUV;
    bool appliedMotion = false;
    bool hasBilateralMotion = false;
    half motionConf = half(0.0);
    float2 motionUV = uv;
    bool motionRefIsB = false;
    if (previewHasMotion && detailScale > half(0.01)) {
        bool isSameSelectAndLow =
            motionDetail.get_width() == lowMidTex.get_width()
            && motionDetail.get_height() == lowMidTex.get_height();
        if (edgeRefine && (!bilateralRescue || isSameSelectAndLow)
            && (!spatialMovingDetail || pairedConfidence == half(0.0))) {
            float2 mdCenter, mdFrac, p00, p10, p01, p11;
            half l00, l10, l01, l11;
            if (previewUseSpec && previewSpecSameMotionLowSize) {
                // Reuse the exact 2x2 gather quad already fetched by previewCatmullRomQuad
                // (MSL 6.12.2 gather order: x=(0,1), y=(1,1), z=(1,0), w=(0,0)), saving 4 fetches/pixel.
                mdCenter = cachedMidCenter;
                mdFrac = cachedMidFrac;
                p00 = mdCenter * cachedMidInvSize;
                p10 = (mdCenter + float2(1.0f, 0.0f)) * cachedMidInvSize;
                p01 = (mdCenter + float2(0.0f, 1.0f)) * cachedMidInvSize;
                p11 = (mdCenter + float2(1.0f, 1.0f)) * cachedMidInvSize;
                l00 = saturate(previewNv12Luma(cachedMidQuad.w));
                l10 = saturate(previewNv12Luma(cachedMidQuad.z));
                l01 = saturate(previewNv12Luma(cachedMidQuad.x));
                l11 = saturate(previewNv12Luma(cachedMidQuad.y));
            } else {
                float2 mdSize = float2(motionDetail.get_width(), motionDetail.get_height());
                float2 mdPos = uv * mdSize;
                mdCenter = floor(mdPos - 0.5f) + 0.5f;
                mdFrac = mdPos - mdCenter;
                p00 = mdCenter / mdSize;
                p10 = (mdCenter + float2(1.0f, 0.0f)) / mdSize;
                p01 = (mdCenter + float2(0.0f, 1.0f)) / mdSize;
                p11 = (mdCenter + float2(1.0f, 1.0f)) / mdSize;
                l00 = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, p00).r));
                l10 = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, p10).r));
                l01 = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, p01).r));
                l11 = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, p11).r));
            }
            half lRange = max(max(l00, l10), max(l01, l11)) - min(min(l00, l10), min(l01, l11));
            if (lRange > half(0.02)) {
                float d00 = abs(float(midY - l00)) + 0.015f * length(mdFrac);
                float d10 = abs(float(midY - l10)) + 0.015f * length(mdFrac - float2(1.0f, 0.0f));
                float d01 = abs(float(midY - l01)) + 0.015f * length(mdFrac - float2(0.0f, 1.0f));
                float d11 = abs(float(midY - l11)) + 0.015f * length(mdFrac - float2(1.0f, 1.0f));
                float2 bestUV = p00;
                float bestD = d00;
                if (d10 < bestD) { bestD = d10; bestUV = p10; }
                if (d01 < bestD) { bestD = d01; bestUV = p01; }
                if (d11 < bestD) { bestUV = p11; }
                md = motionDetail.sample(previewNearestSampler, bestUV);
                if (md.z >= half(1.5)) md.z -= half(2.0);
                bilateralRescue = md.w >= half(3.5);
                if (bilateralRescue) md.w -= half(4.0);
                hudDisocc = !bilateralRescue && md.w >= half(1.5);
                if (hudDisocc) md.w -= half(2.0);
            }
        }
        half wA = md.z;
        half wB = md.w;
        float2 bestDUV = float2(md.xy);
        float2 uvA = uv + t * bestDUV;
        float2 uvB = uv - (1.0f - t) * bestDUV;
        bool inBoundsA = true;
        bool inBoundsB = true;
        if (motionOOBGuard) {
            float2 uvMaxBound = src.uvRect.xy + src.uvRect.zw;
            inBoundsA = !(any(uvA < src.uvRect.xy) || any(uvA > uvMaxBound));
            inBoundsB = !(any(uvB < src.uvRect.xy) || any(uvB > uvMaxBound));
            if (!inBoundsA) wA = half(0.0);
            if (!inBoundsB) wB = half(0.0);
            uvA = clamp(uvA, src.clampRect.xy, src.clampRect.zw);
            uvB = clamp(uvB, src.clampRect.xy, src.clampRect.zw);
        }
        if (spatialMovingDetail) {
            pairedConfidence = smoothstep(half(0.05), half(0.45), min(wA, wB));
        }
        if (wA + wB > half(0.02)) {
            appliedMotion = true;
            hasBilateralMotion = min(wA, wB) >= half(0.35);
            half wa = half(1.0 - t) * wA;
            half wb = half(t) * wB;
            half invWAB = half(1.0) / max(wa + wb, half(1e-4));
            half conf = max(wA, wB) * detailScale;
            motionConf = conf;
            motionRefIsB = wb > wa;
            motionUV = motionRefIsB ? uvB : uvA;
            half srcAY = midY, srcBY = midY;
            half baseAY = midY, baseBY = midY;
            half hiAY = half(0.0), hiBY = half(0.0);
            half2 srcAUV = midUV, srcBUV = midUV;
            half2 hiAUV = half2(0.0), hiBUV = half2(0.0);
            bool singleSidedHUD = staticContourGuard && hudDehalo
                && ((wB > half(0.70) && wA < half(0.05)) || (wA > half(0.70) && wB < half(0.05)));
            bool skipIdentityChroma = shaderGatherOpt && identityLow && !singleSidedHUD;
            bool needsA = !(shaderGatherOpt && identityLow)
                || (hudDehalo && wA > half(0.70) && wB < half(0.05))
                || pairedConfidence > half(0.0);
            bool needsB = !(shaderGatherOpt && identityLow)
                || (hudDehalo && wB > half(0.70) && wA < half(0.05))
                || pairedConfidence > half(0.0);
            if (wA > half(0.01) && needsA) {
                half rawAY = aTex.sample(previewSampler, uvA).r;
                if (identityLow) {
                    if (preDebandActive) {
                        rawAY = debandHDR10LumaWithStep(aTex, uvA, px, src.clampRect, srcTexStep, rawAY, false);
                    }
                    srcAY = saturate(previewNv12Luma(rawAY));
                    baseAY = srcAY;
                    if (!skipIdentityChroma) {
                        srcAUV = aChroma.sample(previewSampler, uvA + u.offsets.xy).rg;
                    }
                } else {
                    half rawBaseAY = lowATex.sample(previewSampler, uvA).r;
                    if (preDebandActive) {
                        rawAY = debandHDR10LumaWithStep(aTex, uvA, px, src.clampRect, srcTexStep, rawAY, false);
                        rawBaseAY = debandHDR10LumaWithStep(lowATex, uvA, px, src.clampRect, srcTexStep, rawBaseAY, true);
                    }
                    srcAY = saturate(previewNv12Luma(rawAY));
                    baseAY = saturate(previewNv12Luma(rawBaseAY));
                    hiAY = srcAY - baseAY;
                    srcAUV = aChroma.sample(previewSampler, uvA + u.offsets.xy).rg;
                    hiAUV = srcAUV - lowAChroma.sample(previewSampler, uvA).rg;
                }
            }
            if (wB > half(0.01) && needsB) {
                half rawBY = bTex.sample(previewSampler, uvB).r;
                if (identityLow) {
                    if (preDebandActive) {
                        rawBY = debandHDR10LumaWithStep(bTex, uvB, px, src.clampRect, srcTexStep, rawBY, false);
                    }
                    srcBY = saturate(previewNv12Luma(rawBY));
                    baseBY = srcBY;
                    if (!skipIdentityChroma) {
                        srcBUV = bChroma.sample(previewSampler, uvB + u.offsets.zw).rg;
                    }
                } else {
                    half rawBaseBY = lowBTex.sample(previewSampler, uvB).r;
                    if (preDebandActive) {
                        rawBY = debandHDR10LumaWithStep(bTex, uvB, px, src.clampRect, srcTexStep, rawBY, false);
                        rawBaseBY = debandHDR10LumaWithStep(lowBTex, uvB, px, src.clampRect, srcTexStep, rawBaseBY, true);
                    }
                    srcBY = saturate(previewNv12Luma(rawBY));
                    baseBY = saturate(previewNv12Luma(rawBaseBY));
                    hiBY = srcBY - baseBY;
                    srcBUV = bChroma.sample(previewSampler, uvB + u.offsets.zw).rg;
                    hiBUV = srcBUV - lowBChroma.sample(previewSampler, uvB).rg;
                }
            }
            half baseY = midY;
            half2 baseUV = midUV;
            bool rejectUncontaminatedDisocc = false;
            bool hudDehaloV2 = (qualityFlags & 16384u) != 0u;
            bool verifiedHUDDisocc = false;
            if (hudDehalo) {
                if (wB > half(0.70) && wA < half(0.05)) {
                    half haloGate = half(1.0) - smoothstep(half(0.04), half(0.12), abs(midY - baseBY));
                    half pull = wB * haloGate * half(0.45);
                    if (staticContourGuard && inBoundsA) {
                        half occA = abs(lowATex.sample(previewSampler, uvA).r - lowBTex.sample(previewSampler, uvA).r)
                            * half(255.0 / 219.0);
                        if (occA < (hudDisocc ? half(0.016) : half(0.028))) {
                            half curAY = saturate(previewNv12Luma(lowATex.sample(previewSampler, uv).r));
                            half curBY = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uv).r));
                            half2 curAUV = lowAChroma.sample(previewSampler, uv).rg;
                            half2 curBUV = lowBChroma.sample(previewSampler, uv).rg;
                            half2 baseBUV = identityLow ? srcBUV : lowBChroma.sample(previewSampler, uvB).rg;
                            half hudY = saturate(previewNv12Luma(lowATex.sample(previewSampler, uvA).r));
                            half2 hudUV = lowAChroma.sample(previewSampler, uvA).rg;
                            half3 midC3 = half3(midY, midUV * half(255.0 / 224.0));
                            half3 curMin3 = half3(min(curAY, curBY), min(curAUV, curBUV) * half(255.0 / 224.0));
                            half3 curMax3 = half3(max(curAY, curBY), max(curAUV, curBUV) * half(255.0 / 224.0));
                            half3 escVec = midC3 - clamp(midC3, curMin3, curMax3);
                            half3 baseC3 = half3(baseBY, baseBUV * half(255.0 / 224.0));
                            half3 hudC3 = half3(hudY, hudUV * half(255.0 / 224.0));
                            half3 vMid = midC3 - baseC3;
                            half3 vHud = hudC3 - baseC3;
                            half hLen = length(vHud);
                            half toward = hLen > half(0.04) ? dot(vMid, vHud) / hLen : half(0.0);
                            half escCheck = hudDisocc
                                ? (hLen > half(0.04) ? dot(escVec, vHud) / hLen : half(0.0))
                                : max(abs(escVec.x), max(abs(escVec.y), abs(escVec.z)));
                            if (hudDehaloV2 && hudDisocc && (escCheck < half(0.028) || toward < half(0.025))) {
                                // Porter-Duff (SIGGRAPH 1984) convex-combination HUD-bleed invariant:
                                // Black-outlined bright HUD digits (e.g. "$7,622") can contaminate midY only if
                                // (1) |escVec.x| explains >= 35% of |midY - baseBY| in the same sign (rejecting
                                // wrong-layer background samples like sky overwriting a dark moving palm tree),
                                // (2) the +/-4px 4K neighbor nuv is itself verified static, and
                                // (3) nY lies strictly beyond midY on the escape side.
                                half dMidBase = midY - baseBY;
                                if (abs(escVec.x) >= max(half(0.028), abs(dMidBase) * half(0.35))
                                    && (escVec.x * dMidBase) > half(0.0)) {
                                    float2 nStep = 4.0f / float2(aTex.get_width(), aTex.get_height());
                                    const float2 nOffs[4] = {
                                        float2(nStep.x, 0.0f), float2(-nStep.x, 0.0f),
                                        float2(0.0f, nStep.y), float2(0.0f, -nStep.y)
                                    };
                                    for (int k = 0; k < 4; ++k) {
                                        float2 nuv = clamp(uvA + nOffs[k], src.clampRect.xy, src.clampRect.zw);
                                        half nYA = saturate(previewNv12Luma(lowATex.sample(previewSampler, nuv).r));
                                        half nYB = saturate(previewNv12Luma(lowBTex.sample(previewSampler, nuv).r));
                                        if (abs(nYA - nYB) >= half(0.016)) continue;
                                        half nY = half(0.5) * (nYA + nYB);
                                        bool beyondMid = escVec.x > half(0.0)
                                            ? (nY > midY + half(0.08))
                                            : (nY < midY - half(0.08));
                                        if (!beyondMid) continue;
                                        half3 nHud = half3(nY, hudUV * half(255.0 / 224.0)) - baseC3;
                                        half nLen = length(nHud);
                                        if (nLen > half(0.04)) {
                                            toward = max(toward, dot(vMid, nHud) / nLen);
                                            escCheck = max(escCheck, dot(escVec, nHud) / nLen);
                                        }
                                    }
                                }
                            }
                            if (escCheck >= half(0.028) && toward >= half(0.025)) {
                                pull = max(pull, wB);
                                verifiedHUDDisocc = true;
                                if (!skipIdentityChroma) {
                                    baseUV = mix(midUV, baseBUV, wB);
                                }
                            } else if (hudDisocc
                                && max(abs(midY - baseBY), max(abs(midUV.x - baseBUV.x), abs(midUV.y - baseBUV.y)) * half(255.0 / 224.0)) >= half(0.045)) {
                                rejectUncontaminatedDisocc = true;
                                pull = half(0.0);
                            }
                        }
                    }
                    baseY = mix(midY, baseBY, pull);
                } else if (wA > half(0.70) && wB < half(0.05)) {
                    half haloGate = half(1.0) - smoothstep(half(0.04), half(0.12), abs(midY - baseAY));
                    half pull = wA * haloGate * half(0.45);
                    if (staticContourGuard && inBoundsB) {
                        half occB = abs(lowATex.sample(previewSampler, uvB).r - lowBTex.sample(previewSampler, uvB).r)
                            * half(255.0 / 219.0);
                        if (occB < (hudDisocc ? half(0.016) : half(0.028))) {
                            half curAY = saturate(previewNv12Luma(lowATex.sample(previewSampler, uv).r));
                            half curBY = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uv).r));
                            half2 curAUV = lowAChroma.sample(previewSampler, uv).rg;
                            half2 curBUV = lowBChroma.sample(previewSampler, uv).rg;
                            half2 baseAUV = identityLow ? srcAUV : lowAChroma.sample(previewSampler, uvA).rg;
                            half hudY = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uvB).r));
                            half2 hudUV = lowBChroma.sample(previewSampler, uvB).rg;
                            half3 midC3 = half3(midY, midUV * half(255.0 / 224.0));
                            half3 curMin3 = half3(min(curAY, curBY), min(curAUV, curBUV) * half(255.0 / 224.0));
                            half3 curMax3 = half3(max(curAY, curBY), max(curAUV, curBUV) * half(255.0 / 224.0));
                            half3 escVec = midC3 - clamp(midC3, curMin3, curMax3);
                            half3 baseC3 = half3(baseAY, baseAUV * half(255.0 / 224.0));
                            half3 hudC3 = half3(hudY, hudUV * half(255.0 / 224.0));
                            half3 vMid = midC3 - baseC3;
                            half3 vHud = hudC3 - baseC3;
                            half hLen = length(vHud);
                            half toward = hLen > half(0.04) ? dot(vMid, vHud) / hLen : half(0.0);
                            half escCheck = hudDisocc
                                ? (hLen > half(0.04) ? dot(escVec, vHud) / hLen : half(0.0))
                                : max(abs(escVec.x), max(abs(escVec.y), abs(escVec.z)));
                            if (hudDehaloV2 && hudDisocc && (escCheck < half(0.028) || toward < half(0.025))) {
                                half dMidBase = midY - baseAY;
                                if (abs(escVec.x) >= max(half(0.028), abs(dMidBase) * half(0.35))
                                    && (escVec.x * dMidBase) > half(0.0)) {
                                    float2 nStep = 4.0f / float2(aTex.get_width(), aTex.get_height());
                                    const float2 nOffs[4] = {
                                        float2(nStep.x, 0.0f), float2(-nStep.x, 0.0f),
                                        float2(0.0f, nStep.y), float2(0.0f, -nStep.y)
                                    };
                                    for (int k = 0; k < 4; ++k) {
                                        float2 nuv = clamp(uvB + nOffs[k], src.clampRect.xy, src.clampRect.zw);
                                        half nYA = saturate(previewNv12Luma(lowATex.sample(previewSampler, nuv).r));
                                        half nYB = saturate(previewNv12Luma(lowBTex.sample(previewSampler, nuv).r));
                                        if (abs(nYA - nYB) >= half(0.016)) continue;
                                        half nY = half(0.5) * (nYA + nYB);
                                        bool beyondMid = escVec.x > half(0.0)
                                            ? (nY > midY + half(0.08))
                                            : (nY < midY - half(0.08));
                                        if (!beyondMid) continue;
                                        half3 nHud = half3(nY, hudUV * half(255.0 / 224.0)) - baseC3;
                                        half nLen = length(nHud);
                                        if (nLen > half(0.04)) {
                                            toward = max(toward, dot(vMid, nHud) / nLen);
                                            escCheck = max(escCheck, dot(escVec, nHud) / nLen);
                                        }
                                    }
                                }
                            }
                            if (escCheck >= half(0.028) && toward >= half(0.025)) {
                                pull = max(pull, wA);
                                verifiedHUDDisocc = true;
                                if (!skipIdentityChroma) {
                                    baseUV = mix(midUV, baseAUV, wA);
                                }
                            } else if (hudDisocc
                                && max(abs(midY - baseAY), max(abs(midUV.x - baseAUV.x), abs(midUV.y - baseAUV.y)) * half(255.0 / 224.0)) >= half(0.045)) {
                                rejectUncontaminatedDisocc = true;
                                pull = half(0.0);
                            }
                        }
                    }
                    baseY = mix(midY, baseAY, pull);
                }
            }
            half singleSideBilateral = (haloSuppress && !verifiedHUDDisocc)
                ? smoothstep(half(0.05), half(0.25), min(wA, wB))
                : half(1.0);
            if ((needsA || needsB) && !rejectUncontaminatedDisocc) {
                half detailY = (hiAY * wa + hiBY * wb) * invWAB;
                half lumaDetailGain = half(1.0);
                if (singleSideBilateral < half(0.999)) {
                    half singleBaseY = wb > wa ? baseBY : baseAY;
                    half singleAgree = half(1.0) - smoothstep(half(0.04), half(0.10), abs(midY - singleBaseY));
                    lumaDetailGain = mix(singleAgree, half(1.0), singleSideBilateral);
                }
                half envMinY = min(midY, min(wA > half(0.1) ? srcAY : midY, wB > half(0.1) ? srcBY : midY));
                half envMaxY = max(midY, max(wA > half(0.1) ? srcAY : midY, wB > half(0.1) ? srcBY : midY));
                y = clamp(baseY + conf * lumaDetailGain * detailY, envMinY, envMaxY);
            }
            if (pairedConfidence > half(0.0)) {
                half agrees = half(1.0) - smoothstep(half(0.012), half(0.045), abs(srcAY - srcBY));
                alignedWeight = pairedConfidence * agrees * detailScale;
                alignedY = mix(srcAY, srcBY, tHalf);
                if (staticW > half(0.0)) {
                    half originalY = saturate(previewNv12Luma(mix(yA, yB, tHalf)));
                    half movement = clamp(sign(alignedY - originalY) * (midY - originalY), half(0.0), half(1.0));
                    staticW *= half(1.0) - alignedWeight * smoothstep(half(0.025), half(0.10), movement);
                }
            }
            if (staticContourGuard && staticW > half(0.001) && min(wA, wB) > half(0.35)) {
                half originalY = saturate(previewNv12Luma(mix(yA, yB, tHalf)));
                half movY = mix(srcAY, srcBY, tHalf);
                half movSup = smoothstep(half(0.35), half(0.75), min(wA, wB))
                    * smoothstep(half(0.020), half(0.060), abs(movY - originalY));
                staticW *= half(1.0) - movSup;
            }
            if (!skipIdentityChroma && !rejectUncontaminatedDisocc) {
                half2 detailUV = (hiAUV * wa + hiBUV * wb) * invWAB;
                half2 uvMin = min(midUV, min(wA > half(0.1) ? srcAUV : midUV, wB > half(0.1) ? srcBUV : midUV));
                half2 uvMax = max(midUV, max(wA > half(0.1) ? srcAUV : midUV, wB > half(0.1) ? srcBUV : midUV));
                outChroma = clamp(baseUV + conf * singleSideBilateral * detailUV, uvMin, uvMax);
            }
            if (bilateralFlowRescue && bilateralRescue && !rejectUncontaminatedDisocc
                && wA > half(0.02) && wB > half(0.02)) {
                half dY4k = abs(srcAY - srcBY);
                half2 dC4k = abs(srcAUV - srcBUV) * half(255.0 / 224.0);
                half err4k = max(dY4k, max(dC4k.x, dC4k.y));
                half agreeHi = isSameSelectAndLow ? half(0.048) : half(0.085);
                half agreeLo = isSameSelectAndLow ? half(0.016) : half(0.030);
                half agree4k = previewReverseSmoothstep(agreeHi, agreeLo, err4k);
                half biW = min(wA, wB) * agree4k * detailScale;
                y = mix(y, mix(srcAY, srcBY, tHalf), biW);
                outChroma = mix(outChroma, mix(srcAUV, srcBUV, tHalf), biW);
                motionConf = max(motionConf, biW);
            }
        }
    }
    bool allowStrokeRecover = !appliedMotion
        || (staticContourGuard && (!hasBilateralMotion || bilateralRescue));
    if (hudDehalo && !lowStatic && allowStrokeRecover && u.weights.y > 0.5f) {
        half syA = aTex.sample(previewSampler, uv).r;
        half syB = bTex.sample(previewSampler, uv).r;
        half dSY = abs(syA - syB) * half(255.0 / 219.0);
        if (dSY < half(0.012)) {
            half nbrGate = staticContourGuard
                ? previewNativeStaticNeighborGate(aTex, bTex, uv, 2.0f * srcTexStep, src.clampRect)
                : half(1.0);
            half localStaticSpan = (staticContourGuard && nbrGate > half(0.1))
                ? previewNativeStaticLocalContrast(
                    aTex, aChroma, bTex, bChroma, uv, srcTexStep, src.clampRect, u.offsets,
                    half(0.5) * (syA + syB), chromaStaticAnchor, haloSuppress ? 4 : 2)
                : half(0.0);
            bool strongLocalEdge = staticContourGuard && localStaticSpan >= half(0.10);
            bool contrastOK = !staticContourGuard
                || (nbrGate > half(0.1)
                    && (strongLocalEdge
                        || (!appliedMotion
                            && (previewHasAnchorMap
                                ? ((uint(fma(float(anchorMap.sample(previewNearestSampler, uv).r), 255.0f, 0.5f)) & 1u) != 0u)
                                : previewHasStaticContrastAnchor(
                                    lowATex, lowAChroma, lowBTex, lowBChroma,
                                    (floor(uv * float2(lowATex.get_width(), lowATex.get_height())) + 0.5f)
                                        / float2(lowATex.get_width(), lowATex.get_height()),
                                    1.0f / float2(lowATex.get_width(), lowATex.get_height()), chromaStaticAnchor)))));
            if (contrastOK) {
                half lowAY = saturate(previewNv12Luma(lowATex.sample(previewSampler, uv).r));
                half lowBY = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uv).r));
                half midDev = max(half(0.0), max(min(lowAY, lowBY) - midY, midY - max(lowAY, lowBY)));
                half midGate = strongLocalEdge
                    ? half(1.0)
                    : (half(1.0) - smoothstep(half(0.025), half(0.065), midDev));
                half stYA = half(0.0), stYB = half(0.0);
                half2 stCA = half2(0.0), stCB = half2(0.0);
                sampleStaticPlane(aTex, aChroma, uv, u.offsets.xy, src, windowAA, false, stYA, stCA);
                sampleStaticPlane(bTex, bChroma, uv, u.offsets.zw, src, windowAA, false, stYB, stCB);
                half dSC = length((stCA - stCB) * half(255.0 / 224.0));
                half strokeW = (half(1.0) - smoothstep(half(0.005), half(0.012), dSY))
                    * (half(1.0) - smoothstep(half(0.012), half(0.024), dSC))
                    * midGate
                    * nbrGate;
                if (strokeW > half(0.01)) {
                    yA = stYA;
                    yB = stYB;
                    caUV = stCA;
                    cbUV = stCB;
                    staticW = max(staticW, strokeW);
                }
            }
        }
    }
    half haloSuppressW = half(0.0);
    bool hudDehaloV2Post = (qualityFlags & 16384u) != 0u;
    if (haloSuppress && previewHasMotion && !lowStatic && motionConf < half(0.35)) {
        half lowAY = saturate(previewNv12Luma(lowATex.sample(previewSampler, uv).r));
        half lowBY = saturate(previewNv12Luma(lowBTex.sample(previewSampler, uv).r));
        half frameDiff = abs(lowAY - lowBY);
        half midEscape = max(half(0.0), max(min(lowAY, lowBY) - midY, midY - max(lowAY, lowBY)));
        haloSuppressW = (half(1.0) - smoothstep(half(0.05), half(0.35), motionConf))
            * smoothstep(half(0.045), half(0.14), frameDiff)
            * smoothstep(half(0.025), half(0.075), midEscape);
    }
    // Static-HUD non-static temporal-spatial color-box dehalo (Karis SIGGRAPH 2014 / Salvi GDC 2016):
    // Strict !lowStatic && staticW < 0.5 guard keeps static minimap icons/HUD strokes 100% untouched.
    // Neutral early-out (`outSat >= 0.025`) skips chroma escape probes on >90% of achromatic 4K pixels.
    if (hudDehaloV2Post && previewHasMotion && !lowStatic && staticW < half(0.5) && !hasBilateralMotion) {
        half fAY = saturate(previewNv12Luma(aTex.sample(previewSampler, uv).r));
        half fBY = saturate(previewNv12Luma(bTex.sample(previewSampler, uv).r));
        half yEsc = max(half(0.0), max(min(fAY, fBY) - y, y - max(fAY, fBY)));
        half2 fAUV = half2(half(0.5));
        half2 fBUV = half2(half(0.5));
        half2 cEscVec = half2(half(0.0));
        half cEscScaled = half(0.0);
        if (chromaStaticAnchor) {
            half2 outSat = abs(outChroma - half2(half(128.0 / 255.0))) * half(255.0 / 224.0);
            if (max(outSat.x, outSat.y) >= half(0.025)) {
                fAUV = lowAChroma.sample(previewSampler, uv).rg;
                fBUV = lowBChroma.sample(previewSampler, uv).rg;
                half2 minC0 = min(fAUV, fBUV);
                half2 maxC0 = max(fAUV, fBUV);
                cEscVec = (outChroma - clamp(outChroma, minC0, maxC0)) * half(255.0 / 224.0);
                cEscScaled = max(abs(cEscVec.x) * half(1.8814), abs(cEscVec.y) * half(1.4746));
            }
        }
        bool hasLumaEsc = yEsc >= half(0.020);
        bool hasChromaEsc = chromaStaticAnchor && cEscScaled >= half(0.034);
        if (hasLumaEsc || hasChromaEsc) {
            half bgMinY = min(fAY, fBY);
            half bgMaxY = max(fAY, fBY);
            half2 bgMinC = min(fAUV, fBUV);
            half2 bgMaxC = max(fAUV, fBUV);
            bool escHigh = hasLumaEsc && (y > bgMaxY);
            bool escLow = hasLumaEsc && (y < bgMinY);
            float2 lStep = 1.0f / float2(lowATex.get_width(), lowATex.get_height());
            // 1) Check L2-resident low-res static HUD anchor on escape side FIRST so 99% of moving
            // background pixels never pay 4K off-center aTex/bTex fetches. Inner ring (4..9 low-res px)
            // catches luma text halos; symmetric outer ring (16..28 low-res px, chroma-escape only)
            // catches fast-pan VT-warped chromatic HUD ghosts (e.g. shifted red/blue/purple UI copies).
            const float2 hudRing[28] = {
                float2(4.0f, 0.0f), float2(-4.0f, 0.0f), float2(0.0f, 4.0f), float2(0.0f, -4.0f),
                float2(9.0f, 0.0f), float2(-9.0f, 0.0f), float2(0.0f, 9.0f), float2(0.0f, -9.0f),
                float2(8.0f, -6.0f), float2(-8.0f, -6.0f), float2(8.0f, 6.0f), float2(-8.0f, 6.0f),
                float2(16.0f, 0.0f), float2(-16.0f, 0.0f), float2(0.0f, 16.0f), float2(0.0f, -16.0f),
                float2(14.0f, -14.0f), float2(-14.0f, -14.0f), float2(14.0f, 14.0f), float2(-14.0f, 14.0f),
                float2(28.0f, 0.0f), float2(-28.0f, 0.0f), float2(0.0f, 24.0f), float2(0.0f, -24.0f),
                float2(28.0f, -16.0f), float2(-28.0f, -16.0f), float2(28.0f, 16.0f), float2(-28.0f, 16.0f)
            };
            int ringCount = hasChromaEsc ? 28 : 12;
            bool staticOnEscSide = false;
            bool matchedChromaGhost = false;
            for (int r = 0; r < ringCount; ++r) {
                float2 puv = clamp(uv + hudRing[r] * lStep, src.clampRect.xy, src.clampRect.zw);
                if (previewHasAnchorMap) {
                    uint aBits = uint(fma(float(anchorMap.sample(previewNearestSampler, puv).r), 255.0f, 0.5f));
                    if ((aBits & 1u) == 0u) continue;
                }
                half rA = saturate(previewNv12Luma(lowATex.sample(previewSampler, puv).r));
                half rB = saturate(previewNv12Luma(lowBTex.sample(previewSampler, puv).r));
                if (abs(rA - rB) < half(0.014)) {
                    half sY = half(0.5) * (rA + rB);
                    bool lumaSideOK = (r < 12) && ((escHigh && sY > y + half(0.06)) || (escLow && sY < y - half(0.06)));
                    bool chromaSideOK = false;
                    if (hasChromaEsc && !lumaSideOK) {
                        half2 rCA = lowAChroma.sample(previewSampler, puv).rg;
                        half2 rCB = lowBChroma.sample(previewSampler, puv).rg;
                        half2 dRC = abs(rCA - rCB) * half(255.0 / 224.0);
                        if (max(dRC.x, dRC.y) < half(0.016)) {
                            half2 sC = half(0.5) * (rCA + rCB);
                            half2 sEsc = (sC - clamp(sC, bgMinC, bgMaxC)) * half(255.0 / 224.0);
                            bool cbMatch = abs(cEscVec.x) * half(1.8814) >= half(0.034)
                                && (sEsc.x * cEscVec.x > half(0.0))
                                && (abs(sEsc.x) >= abs(cEscVec.x) * half(0.85));
                            bool crMatch = abs(cEscVec.y) * half(1.4746) >= half(0.034)
                                && (sEsc.y * cEscVec.y > half(0.0))
                                && (abs(sEsc.y) >= abs(cEscVec.y) * half(0.85));
                            chromaSideOK = cbMatch || crMatch;
                        }
                    }
                    if ((lumaSideOK || chromaSideOK)
                        && (previewHasAnchorMap
                            || previewHasStaticContrastAnchor(
                                lowATex, lowAChroma, lowBTex, lowBChroma,
                                (floor(puv * float2(lowATex.get_width(), lowATex.get_height())) + 0.5f) * lStep,
                                lStep, chromaStaticAnchor))) {
                        staticOnEscSide = true;
                        matchedChromaGhost = chromaSideOK;
                        break;
                    }
                }
            }
            if (staticOnEscSide) {
                if (matchedChromaGhost) {
                    half2 fullCA = aChroma.sample(previewSampler, uv + u.offsets.xy).rg;
                    half2 fullCB = bChroma.sample(previewSampler, uv + u.offsets.zw).rg;
                    bgMinC = min(bgMinC, min(fullCA, fullCB));
                    bgMaxC = max(bgMaxC, max(fullCA, fullCB));
                }
                // 2) Motion-safe 4K non-static color hull at +-4px / +-8px 4K (+-2 / +-4 px 1056p)
                const float2 bgPts[8] = {
                    float2(2.0f, 0.0f), float2(-2.0f, 0.0f), float2(0.0f, 2.0f), float2(0.0f, -2.0f),
                    float2(4.0f, 0.0f), float2(-4.0f, 0.0f), float2(0.0f, 4.0f), float2(0.0f, -4.0f)
                };
                for (int k = 0; k < 8; ++k) {
                    float2 luv = clamp(uv + bgPts[k] * lStep, src.clampRect.xy, src.clampRect.zw);
                    half lA = saturate(previewNv12Luma(aTex.sample(previewSampler, luv).r));
                    half lB = saturate(previewNv12Luma(bTex.sample(previewSampler, luv).r));
                    half dLY = abs(lA - lB);
                    if (dLY >= half(0.030)) {
                        bgMinY = min(bgMinY, min(lA, lB));
                        bgMaxY = max(bgMaxY, max(lA, lB));
                    }
                    if (matchedChromaGhost) {
                        half2 lCA = aChroma.sample(previewSampler, luv + u.offsets.xy).rg;
                        half2 lCB = bChroma.sample(previewSampler, luv + u.offsets.zw).rg;
                        half2 dLC = abs(lCA - lCB) * half(255.0 / 224.0);
                        if (dLY >= half(0.030) || max(dLC.x, dLC.y) >= half(0.025)) {
                            bgMinC = min(bgMinC, min(lCA, lCB));
                            bgMaxC = max(bgMaxC, max(lCA, lCB));
                        }
                    }
                }
                half clampedY = clamp(y, bgMinY, bgMaxY);
                half escBgY = abs(y - clampedY);
                half2 clampedC = matchedChromaGhost ? clamp(outChroma, bgMinC, bgMaxC) : outChroma;
                half2 escBgCVec = abs(outChroma - clampedC) * half(255.0 / 224.0);
                half escBgC = matchedChromaGhost
                    ? max(escBgCVec.x * half(1.8814), escBgCVec.y * half(1.4746))
                    : half(0.0);
                half clampW = max(
                    escBgY >= half(0.016) ? smoothstep(half(0.016), half(0.038), escBgY) : half(0.0),
                    escBgC >= half(0.034) ? smoothstep(half(0.034), half(0.074), escBgC) : half(0.0));
                if (clampW > half(0.001)) {
                    y = mix(y, clampedY, clampW);
                    if (matchedChromaGhost) {
                        outChroma = mix(outChroma, clampedC, clampW);
                    } else {
                        half2 lAUV = lowAChroma.sample(previewSampler, uv).rg;
                        half2 lBUV = lowBChroma.sample(previewSampler, uv).rg;
                        half2 cClamp = clamp(outChroma, min(lAUV, lBUV), max(lAUV, lBUV));
                        outChroma = mix(outChroma, cClamp, clampW);
                    }
                }
            }
        }
    }
    half casGain = adaptiveCAS ? half(1.45) * (half(1.0) - half(0.65) * motionConf) : half(1.0);
    casGain *= (half(1.0) - half(0.88) * haloSuppressW) * (half(1.0) - vtBorderCorruptW);
    half casStrength = half(u.weights.z) * casGain * detailScale;
    if (casStrength > half(0.001)) {
        float2 casStep = 0.75f / float2(lowMidTex.get_width(), lowMidTex.get_height());
        float2 uvN = motionOOBGuard ? clamp(uv + float2(0.0f, -casStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f, -casStep.y));
        float2 uvS = motionOOBGuard ? clamp(uv + float2(0.0f,  casStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f,  casStep.y));
        float2 uvE = motionOOBGuard ? clamp(uv + float2( casStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2( casStep.x, 0.0f));
        float2 uvW = motionOOBGuard ? clamp(uv + float2(-casStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2(-casStep.x, 0.0f));
        half n = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvN).r));
        half so = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvS).r));
        half e = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvE).r));
        half w = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvW).r));
        half mn = min(y, min(min(n, so), min(e, w)));
        half mx = max(y, max(max(n, so), max(e, w)));
        half amp = clamp(min(mn, half(1.0) - mx) / max(mx, half(1e-4)), half(0.0), half(1.0));
        half kCas = max(-casStrength * sqrt(amp), half(-0.20));
        y = clamp((y + kCas * (n + so + e + w)) / (half(1.0) + half(4.0) * kCas), mn, mx);
    }
    if (alignedWeight > half(0.001)) {
        y = mix(y, alignedY, alignedWeight);
    }
    if (staticW > half(0.001)) {
        half debYA = yA;
        half debYB = yB;
        if (preDebandActive) {
            debYA = debandHDR10LumaWithStep(aTex, uv, px, src.clampRect, srcTexStep, yA, false);
            debYB = debandHDR10LumaWithStep(bTex, uv, px, src.clampRect, srcTexStep, yB, false);
        }
        half rawStaticMixY = mix(debYA, debYB, tHalf);
        y = mix(y, saturate(previewNv12Luma(rawStaticMixY)), staticW);
        outChroma = mix(outChroma, mix(caUV, cbUV, tHalf), staticW);
    }
    if ((!previewUseSpec || previewSpecHasRCAS) && rcasStrength > half(0.001)) {
        half rC, rN, rS, rE, rW;
        if (staticW > half(0.5)) {
            rC = saturate(previewNv12Luma(mix(yA, yB, tHalf)));
            rN = saturate(previewNv12Luma(mix(
                aTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                bTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                tHalf)));
            rS = saturate(previewNv12Luma(mix(
                aTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                bTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).r,
                tHalf)));
            rE = saturate(previewNv12Luma(mix(
                aTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                bTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                tHalf)));
            rW = saturate(previewNv12Luma(mix(
                aTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                bTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).r,
                tHalf)));
        } else if (appliedMotion && motionConf > half(0.25)) {
            texture2d<half, access::sample> refTex = motionRefIsB ? bTex : aTex;
            float2 mC = motionOOBGuard ? clamp(motionUV, src.clampRect.xy, src.clampRect.zw) : motionUV;
            float2 mN = motionOOBGuard ? clamp(motionUV + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (motionUV + float2(0.0f, -pxUVStep.y));
            float2 mS = motionOOBGuard ? clamp(motionUV + float2(0.0f,  pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (motionUV + float2(0.0f,  pxUVStep.y));
            float2 mE = motionOOBGuard ? clamp(motionUV + float2( pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (motionUV + float2( pxUVStep.x, 0.0f));
            float2 mW = motionOOBGuard ? clamp(motionUV + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (motionUV + float2(-pxUVStep.x, 0.0f));
            rC = saturate(previewNv12Luma(refTex.sample(previewSampler, mC).r));
            rN = saturate(previewNv12Luma(refTex.sample(previewSampler, mN).r));
            rS = saturate(previewNv12Luma(refTex.sample(previewSampler, mS).r));
            rE = saturate(previewNv12Luma(refTex.sample(previewSampler, mE).r));
            rW = saturate(previewNv12Luma(refTex.sample(previewSampler, mW).r));
        } else {
            float2 fN = motionOOBGuard ? clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f, -pxUVStep.y));
            float2 fS = motionOOBGuard ? clamp(uv + float2(0.0f,  pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f,  pxUVStep.y));
            float2 fE = motionOOBGuard ? clamp(uv + float2( pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2( pxUVStep.x, 0.0f));
            float2 fW = motionOOBGuard ? clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2(-pxUVStep.x, 0.0f));
            rC = (shaderGatherOpt && !preDebandActive && !windowAA)
                ? midY
                : saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uv).r));
            rN = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fN).r));
            rS = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fS).r));
            rE = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fE).r));
            rW = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fW).r));
        }
        half effectiveRCAS = rcasStrength;
        if (staticW <= half(0.5) && (!appliedMotion || motionConf <= half(0.25))) {
            effectiveRCAS *= (half(1.0) - half(0.85) * haloSuppressW) * (half(1.0) - vtBorderCorruptW);
        }
        y = previewApplyLumaRCAS(
            y, saturate(y + (rN - rC)), saturate(y + (rS - rC)),
            saturate(y + (rE - rC)), saturate(y + (rW - rC)), effectiveRCAS);
    }
    if (hdr10Deband && !preDetailHDRDeband && hdrMode >= 1u && !windowAA && vtBorderCorruptW < half(0.01)) {
        half rawOutY = clamp(fma(y, half(219.0 / 255.0), half(16.0 / 255.0)), half(16.0 / 255.0), half(235.0 / 255.0));
        rawOutY = debandHDR10Luma(lowMidTex, uv, px, src.clampRect, rawOutY);
        y = saturate(previewNv12Luma(rawOutY));
    }
    half2 cbcr = fma(outChroma, half(255.0 / 224.0), half(-128.0 / 224.0));
    half3 rgb = finalizePreviewColor(decodeYCbCr(y, cbcr, hdrMode), colorMode);
    if ((!previewUseSpec || previewSpecDitherEnabled) && u.split.z > 0.0f) {
        rgb = saturate(rgb + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
    }
    return half4(rgb, half(1.0));
}
static inline half3 sampleBGRAPixels(
    texture2d<half, access::sample> tex, float2 uv, SourceUniforms src, bool windowAA
) {
    if (windowAA) {
        float2 d = src.fitMax.zw;
        float2 uv0 = clamp(uv + float2(-d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv1 = clamp(uv + float2( d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv2 = clamp(uv + float2(-d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv3 = clamp(uv + float2( d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        return (tex.sample(previewSampler, uv0).rgb
              + tex.sample(previewSampler, uv1).rgb
              + tex.sample(previewSampler, uv2).rgb
              + tex.sample(previewSampler, uv3).rgb) * half(0.25);
    }
    return tex.sample(previewSampler, uv).rgb;
}
// Opt-in EXP-4: fused single-pass hybrid midpoint decode for 32BGRA sources (window capture),
// eliminating the full-resolution 32BGRA intermediate write/readback and CPU waitUntilCompleted()
// while leaving the 4K 420v previewHybridFragment hot path bit-exact untouched.
fragment half4 previewHybridBGRAFragment(
    PreviewVertex in [[stage_in]],
    texture2d<half, access::sample> aTex [[texture(0)]],
    texture2d<half, access::sample> bTex [[texture(1)]],
    texture2d<half, access::sample> lowATex [[texture(2)]],
    texture2d<half, access::sample> lowAChroma [[texture(3)]],
    texture2d<half, access::sample> lowBTex [[texture(4)]],
    texture2d<half, access::sample> lowBChroma [[texture(5)]],
    texture2d<half, access::sample> lowMidTex [[texture(6)]],
    texture2d<half, access::sample> lowMidChroma [[texture(7)]],
    constant HybridPreviewUniforms &u [[buffer(0)]]
) {
    float2 px = in.position.xy;
    SourceUniforms src = u.primary;
    if (px.x < src.fitRect.x || px.x >= src.fitMax.x || px.y < src.fitRect.y || px.y >= src.fitMax.y) {
        return half4(half3(0.0h), half(1.0));
    }
    uint postFlags = uint(u.post.y + 0.5f);
    bool bilateralChroma = (postFlags & 1u) != 0u;
    bool full2LSBDither = (postFlags & 8u) != 0u;
    bool bt2020 = src.flags.x < -0.5f;
    uint lowHDRMode = bt2020 ? 3u : 0u;
    float colorMode = src.flags.y;
    half rcasStrength = half(u.post.x);
    if (u.split.x > 0.5f && px.x < u.split.y) {
        half3 orig = sampleSourcePreFinalize(aTex, aTex, src, px, false, false, true);
        if (rcasStrength > half(0.001)) {
            half3 n = sampleSourcePreFinalize(aTex, aTex, src, px + float2(0.0f, -1.0f), false, false, true);
            half3 s = sampleSourcePreFinalize(aTex, aTex, src, px + float2(0.0f, 1.0f), false, false, true);
            half3 e = sampleSourcePreFinalize(aTex, aTex, src, px + float2(1.0f, 0.0f), false, false, true);
            half3 w = sampleSourcePreFinalize(aTex, aTex, src, px + float2(-1.0f, 0.0f), false, false, true);
            orig = previewApplyRCAS(orig, n, s, e, w, rcasStrength, bt2020);
        }
        orig = finalizePreviewColor(orig, colorMode);
        if (u.split.z > 0.0f) orig = saturate(orig + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
        return half4(orig, half(1.0));
    }
    float2 normalized = (px - src.fitRect.xy) * src.fitRect.zw;
    float2 uv = clamp(fma(normalized, src.uvRect.zw, src.uvRect.xy), src.clampRect.xy, src.clampRect.zw);
    uint qualityFlags = uint(u.weights.w + 0.5f);
    bool edgeRefine = (qualityFlags & 1u) != 0u;
    bool iconEnvelope = (qualityFlags & 16u) != 0u;
    bool adaptiveCAS = (qualityFlags & 32u) != 0u;
    bool identityLow = (qualityFlags & 64u) != 0u;
    bool motionOOBGuard = (qualityFlags & 256u) != 0u;
    bool shaderGatherOpt = (qualityFlags & 512u) != 0u;
    bool vtBorderGuard = (qualityFlags & 8192u) != 0u;
    half tHalf = half(u.weights.x);
    float2 pxUVStep = src.fitRect.zw * src.uvRect.zw;
    bool windowAA = u.split.w > 0.5f && src.fitMax.z > 0.0f;
    float srcPixelsPerOutPixel = windowAA ? (float(aTex.get_width()) * src.fitMax.z * 4.0f) : 1.0f;
    half detailScale = windowAA ? half(1.0f - smoothstep(1.0f, 2.0f, srcPixelsPerOutPixel)) : half(1.0);

    bool lowStatic = false;
    if (u.weights.y > 0.5f) {
        half3 la = previewLowBlur(lowATex, lowAChroma, uv, lowHDRMode);
        half3 lb = previewLowBlur(lowBTex, lowBChroma, uv, lowHDRMode);
        lowStatic = length(la - lb) < half(0.012);
    }
    half staticW = half(0.0);
    half3 staticRGB = half3(0.0);
    if (lowStatic) {
        half3 ca = sampleBGRAPixels(aTex, uv, src, windowAA);
        half3 cb = sampleBGRAPixels(bTex, uv, src, windowAA);
        staticW = previewReverseSmoothstep(half(0.022), half(0.011), length(ca - cb));
        if (iconEnvelope && staticW > half(0.001)) {
            staticW *= half(1.0) - previewIconEnvelopeRelease(
                lowATex, lowAChroma, lowBTex, lowBChroma, lowMidTex, lowMidChroma, uv);
        }
        staticRGB = mix(ca, cb, tHalf);
        if (staticW >= half(0.999)) {
            half3 outStatic = staticRGB;
            if (rcasStrength > half(0.001)) {
                half3 cN = mix(
                    aTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).rgb,
                    bTex.sample(previewSampler, clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).rgb,
                    tHalf);
                half3 cS = mix(
                    aTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).rgb,
                    bTex.sample(previewSampler, clamp(uv + float2(0.0f, pxUVStep.y), src.clampRect.xy, src.clampRect.zw)).rgb,
                    tHalf);
                half3 cE = mix(
                    aTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).rgb,
                    bTex.sample(previewSampler, clamp(uv + float2(pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).rgb,
                    tHalf);
                half3 cW = mix(
                    aTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).rgb,
                    bTex.sample(previewSampler, clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw)).rgb,
                    tHalf);
                outStatic = previewApplyRCAS(outStatic, cN, cS, cE, cW, rcasStrength, bt2020);
            }
            half3 rgb = finalizePreviewColor(outStatic, colorMode);
            if (u.split.z > 0.0f) rgb = saturate(rgb + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
            return half4(rgb, half(1.0));
        }
    }

    half midY;
    if (windowAA && srcPixelsPerOutPixel > 2.0f) {
        float2 d = src.fitMax.zw;
        float2 uv0 = clamp(uv + float2(-d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv1 = clamp(uv + float2( d.x, -d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv2 = clamp(uv + float2(-d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        float2 uv3 = clamp(uv + float2( d.x,  d.y), src.clampRect.xy, src.clampRect.zw);
        half mLuma = (lowMidTex.sample(previewSampler, uv0).r
                    + lowMidTex.sample(previewSampler, uv1).r
                    + lowMidTex.sample(previewSampler, uv2).r
                    + lowMidTex.sample(previewSampler, uv3).r) * half(0.25);
        midY = saturate(previewNv12Luma(mLuma));
    } else {
        bool identityOutputMatch = shaderGatherOpt && identityLow
            && abs(pxUVStep.x * float(lowMidTex.get_width()) - 1.0f) < 1e-3f
            && abs(pxUVStep.y * float(lowMidTex.get_height()) - 1.0f) < 1e-3f;
        half midRaw = identityOutputMatch
            ? lowMidTex.sample(previewSampler, uv).r
            : half(previewCatmullRom(lowMidTex, uv, edgeRefine, shaderGatherOpt));
        midY = saturate(previewNv12Luma(midRaw));
    }
    half midRawY = clamp(fma(midY, half(219.0 / 255.0), half(16.0 / 255.0)), half(16.0 / 255.0), half(235.0 / 255.0));
    half2 midUV = bilateralChroma
        ? sampleBilateralChroma(lowMidTex, lowMidChroma, uv, float2(0.0f), midRawY, shaderGatherOpt)
        : lowMidChroma.sample(previewSampler, uv).rg;
    half vtBorderCorruptW = vtBorderGuard
        ? previewVTVerticalBorderGuard(
            lowATex, lowAChroma, lowBTex, lowBChroma, lowMidTex, uv, float2(0.0f), tHalf, midY, midUV)
        : half(0.0);

    half y = midY;
    half casGain = (adaptiveCAS ? half(1.45) : half(1.0)) * (half(1.0) - vtBorderCorruptW);
    half casStrength = half(u.weights.z) * casGain * detailScale;
    if (casStrength > half(0.001)) {
        float2 casStep = 0.75f / float2(lowMidTex.get_width(), lowMidTex.get_height());
        float2 uvN = motionOOBGuard ? clamp(uv + float2(0.0f, -casStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f, -casStep.y));
        float2 uvS = motionOOBGuard ? clamp(uv + float2(0.0f,  casStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f,  casStep.y));
        float2 uvE = motionOOBGuard ? clamp(uv + float2( casStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2( casStep.x, 0.0f));
        float2 uvW = motionOOBGuard ? clamp(uv + float2(-casStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2(-casStep.x, 0.0f));
        half n = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvN).r));
        half so = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvS).r));
        half e = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvE).r));
        half w = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uvW).r));
        half mn = min(y, min(min(n, so), min(e, w)));
        half mx = max(y, max(max(n, so), max(e, w)));
        half amp = clamp(min(mn, half(1.0) - mx) / max(mx, half(1e-4)), half(0.0), half(1.0));
        half kCas = max(-casStrength * sqrt(amp), half(-0.20));
        y = clamp((y + kCas * (n + so + e + w)) / (half(1.0) + half(4.0) * kCas), mn, mx);
    }
    if (rcasStrength > half(0.001) && staticW <= half(0.5)) {
        float2 fN = motionOOBGuard ? clamp(uv + float2(0.0f, -pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f, -pxUVStep.y));
        float2 fS = motionOOBGuard ? clamp(uv + float2(0.0f,  pxUVStep.y), src.clampRect.xy, src.clampRect.zw) : (uv + float2(0.0f,  pxUVStep.y));
        float2 fE = motionOOBGuard ? clamp(uv + float2( pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2( pxUVStep.x, 0.0f));
        float2 fW = motionOOBGuard ? clamp(uv + float2(-pxUVStep.x, 0.0f), src.clampRect.xy, src.clampRect.zw) : (uv + float2(-pxUVStep.x, 0.0f));
        half rC = (shaderGatherOpt && !windowAA) ? midY : saturate(previewNv12Luma(lowMidTex.sample(previewSampler, uv).r));
        half rN = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fN).r));
        half rS = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fS).r));
        half rE = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fE).r));
        half rW = saturate(previewNv12Luma(lowMidTex.sample(previewSampler, fW).r));
        half effectiveRCAS = rcasStrength * (half(1.0) - vtBorderCorruptW);
        y = previewApplyLumaRCAS(
            y, saturate(y + (rN - rC)), saturate(y + (rS - rC)),
            saturate(y + (rE - rC)), saturate(y + (rW - rC)), effectiveRCAS);
    }

    half2 cbcr = fma(midUV, half(255.0 / 224.0), half(-128.0 / 224.0));
    half3 color = decodeYCbCr(y, cbcr, lowHDRMode);
    if (staticW > half(0.001)) {
        color = mix(color, staticRGB, staticW);
    }
    half3 rgb = finalizePreviewColor(color, colorMode);
    if (u.split.z > 0.0f) rgb = saturate(rgb + half3(triangularDither(px, full2LSBDither) * half(u.split.z)));
    return half4(rgb, half(1.0));
}
