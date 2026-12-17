#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
vertex V yuy2Vertex(uint vid [[vertex_id]]) {
    float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
    float2 u[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
    return V { float4(p[vid],0,1), u[vid] };
}
fragment float4 yuy2Fragment(V in [[stage_in]],
                             texture2d<float> tex [[texture(0)]],
                             constant float2& sz [[buffer(0)]]) {
    float px = in.uv.x * sz.x;
    int col = int(px);
    float tw = sz.x * 0.5;
    constexpr sampler s(filter::nearest);
    float4 t = tex.sample(s, float2((float(col/2)+0.5)/tw, in.uv.y));
    float y = (col % 2 == 0) ? t.r : t.b;
    float cb = t.g - 0.5, cr = t.a - 0.5;
    return float4(saturate(float3(y+1.402*cr, y-0.344136*cb-0.714136*cr, y+1.772*cb)), 1.0);
}

// MJPEG/VT display path (MetalFrameRenderer): BGRA passthrough quad with
// box-filtered downscale. taps==1 -> plain bilinear (byte-exact at 1:1);
// taps==N -> NxN grid of bilinear taps averaged over the destination pixel's
// source footprint (footprintUV = src texels per dest pixel, in UV units).
struct FV { float4 pos [[position]]; float2 uv; };
vertex FV frameVertex(uint vid [[vertex_id]]) {
    float2 p[4] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(1,1) };
    float2 u[4] = { float2(0,1), float2(1,1), float2(0,0), float2(1,0) };
    return FV { float4(p[vid],0,1), u[vid] };
}
struct FrameUniforms { float2 footprintUV; int taps; int pad; };
fragment float4 frameFragment(FV in [[stage_in]],
                              texture2d<float> tex [[texture(0)]],
                              constant FrameUniforms& U [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    if (U.taps <= 1) return float4(tex.sample(s, in.uv).rgb, 1.0);
    float3 acc = float3(0.0);
    for (int j = 0; j < U.taps; j++) {
        for (int i = 0; i < U.taps; i++) {
            float2 off = (float2(float(i), float(j)) + 0.5) / float(U.taps) - 0.5;
            acc += tex.sample(s, in.uv + off * U.footprintUV).rgb;
        }
    }
    return float4(acc / float(U.taps * U.taps), 1.0);
}
// Biplanar 420 variant (full-range BT.601): tex0 = luma R8, tex1 = CbCr RG.
// Same footprintUV taps serve both planes (offsets normalize identically).
fragment float4 frameFragment420(FV in [[stage_in]],
                                 texture2d<float> yTex [[texture(0)]],
                                 texture2d<float> uvTex [[texture(1)]],
                                 constant FrameUniforms& U [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float yAcc = 0.0;
    float2 uvAcc = float2(0.0);
    int taps = max(U.taps, 1);
    for (int j = 0; j < taps; j++) {
        for (int i = 0; i < taps; i++) {
            float2 off = (taps <= 1) ? float2(0.0)
                : (float2(float(i), float(j)) + 0.5) / float(taps) - 0.5;
            float2 tuv = in.uv + off * U.footprintUV;
            yAcc += yTex.sample(s, tuv).r;
            uvAcc += uvTex.sample(s, tuv).rg;
        }
    }
    float y = yAcc / float(taps * taps);
    float2 uvv = uvAcc / float(taps * taps);
    float cb = uvv.r - 0.5, cr = uvv.g - 0.5;
    return float4(saturate(float3(y + 1.402 * cr, y - 0.344136 * cb - 0.714136 * cr, y + 1.772 * cb)), 1.0);
}
