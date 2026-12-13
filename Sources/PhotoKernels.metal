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

    // A continuous density curve through 18% gray and the stock's safe white.
    // The last segment reserves space for scene highlights and optical spill.
    float4 filmDensity(sample_t source, float gain, float white) {
        float3 rgb = max(source.rgb, 0.0f);
        float peak = max(rgb.r, max(rgb.g, rgb.b));
        float x = min(peak, 1.0f);
        float t = max(0.0f, x - 0.18f) / 0.82f;
        float y = gain * x + (white - gain) * t * t;
        float tail = max(0.0f, peak - 1.0f) * (gain + 2.0f * (white - gain) / 0.82f);
        y += 0.08f * tail / (0.08f + tail);
        return float4(rgb * (peak > 0.00001f ? y / peak : gain), source.a);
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
