#include <metal_stdlib>
#include <CoreImage/CoreImage.h>
using namespace metal;

extern "C" {
namespace coreimage {
    float4 photoShoulder(sample_t source) {
        float3 rgb = max(source.rgb, 0.0f);
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        float above = max(0.0f, peak - 0.64f);
        float mapped = 0.64f + 0.36f * above / (0.36f + above);
        return float4(rgb * (peak > 0.64f ? mapped / peak : 1.0f), source.a);
    }

    // Preserve the neutral ramp of LUTs that run out of highlight headroom.
    float4 lutShoulder(sample_t source, float ceiling) {
        float3 rgb = max(source.rgb, 0.0f);
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        float knee = min(0.58f, 2.0f * ceiling - 1.10f);
        float above = max(0.0f, min(peak, 1.0f) - knee);
        float t = above / (1.0f - knee);
        float mapped = knee + above - (1.0f - ceiling) * t * t;
        return float4(rgb * (peak > knee ? mapped / peak : 1.0f), source.a);
    }

    static inline float srgbEncode(float v) {
        return v <= 0.0031308f ? v * 12.92f : 1.055f * pow(v, 1.0f / 2.4f) - 0.055f;
    }

    static inline float srgbDecode(float v) {
        return v <= 0.04045f ? v / 12.92f : pow((v + 0.055f) / 1.055f, 2.4f);
    }

    // 取景对齐成片：按学到的 17 点亮度曲线（sRGB 编码亮度）缩放，颜色比例不变。
    // 缩放后超出 1 的颜色保持亮度往白色收，不因截断变色。
    float4 finderCurve(sample_t source, float4 k0, float4 k1, float4 k2, float4 k3, float k4) {
        float3 rgb = max(source.rgb, 0.0f);
        float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        if (y <= 0.00001f) { return float4(rgb, source.a); }
        float knots[17] = { k0.x, k0.y, k0.z, k0.w, k1.x, k1.y, k1.z, k1.w,
                            k2.x, k2.y, k2.z, k2.w, k3.x, k3.y, k3.z, k3.w, k4 };
        float t = clamp(srgbEncode(min(y, 1.0f)), 0.0f, 1.0f) * 16.0f;
        int i = min(int(t), 15);
        float encoded = mix(knots[i], knots[i + 1], t - float(i));
        float target = srgbDecode(encoded) * max(1.0f, y);
        float3 out = rgb * (target / y);
        float peak = max(out.r, max(out.g, out.b));
        if (peak > 1.0f && target < 1.0f) {
            out = target + (out - target) * ((1.0f - target) / (peak - target));
        }
        return float4(out, source.a);
    }

    float4 opticalLight(sample_t source) {
        float luminance = dot(max(source.rgb, 0.0f), float3(0.2126f, 0.7152f, 0.0722f));
        return float4(source.rgb * (smoothstep(0.48f, 1.0f, luminance) * 0.4f), 1.0f);
    }

    static inline uint grainHash(uint2 cell, uint seed) {
        uint value = cell.x * 0x9e3779b9u ^ cell.y * 0x85ebca6bu ^ seed;
        value ^= value >> 16;
        value *= 0x7feb352du;
        value ^= value >> 15;
        value *= 0x846ca68bu;
        return value ^ (value >> 16);
    }

    float4 photoGrain(sample_t source, float amount, float scale, float seed, destination pixel) {
        uint2 cell = uint2(floor(pixel.coord() / scale));
        uint hash = grainHash(cell, uint(seed));
        float noise = float(hash & 0xffffu) / 65535.0f + float(hash >> 16) / 65535.0f - 1.0f;
        float luminance = dot(max(source.rgb, 0.0f), float3(0.2126f, 0.7152f, 0.0722f));
        float response = sqrt(min(1.0f, luminance)) * (1.0f - smoothstep(0.4f, 1.0f, luminance));
        return float4(max(0.0f, source.rgb + noise * amount * response), source.a);
    }

    float4 finderZebra(sample_t source, sample_t frame, destination pixel) {
        float peak = max(source.r, max(source.g, source.b));
        float2 point = pixel.coord();
        if (peak >= 0.95f && fmod(point.x + point.y, 16.0f) < 7.0f) {
            return float4(1.0f, 0.35f, 0.03f, 1.0f);
        }
        return frame;
    }

    float4 finderPeaks(sample_t edges, sample_t frame) {
        float edge = max(edges.r, max(edges.g, edges.b));
        return edge > 0.19f ? float4(0.04f, 1.0f, 0.43f, 1.0f) : frame;
    }
}
}
