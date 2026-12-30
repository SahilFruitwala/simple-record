// The compositor's Metal shaders, compiled at launch with
// `makeLibrary(source:)` (SwiftPM doesn't build .metal files; compiling
// takes a few milliseconds and happens once).
//
// Every layer is one quad. The fragment shader integrates the layer over the
// shutter: at each tap time s in [0, 1] the layer's rectangle and the part of
// its source it shows are interpolated between shutter open and close, the
// pixel is mapped into the layer, shaped by a signed distance (rounded rect,
// circle, pill, squircle), bordered and sampled. Averaging the taps is real
// motion blur for anything affine: zoom, pan, moves, resizes and fades.
// A still layer takes one tap.

let shaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct LayerUniforms {
    float4 rectOpen;      // x, y, w, h in output pixels at shutter open
    float4 rectClose;     // ... at shutter close (the frame's time)
    float4 uvOpen;        // part of the source shown, 0-1 (x, y, w, h)
    float4 uvClose;
    float4 color;         // solid color content, premultiplied later
    float4 borderColor;
    float4 shadowColor;   // rgb + opacity
    float2 outputSize;
    float2 shadowOffset;  // pixels
    float2 sourceSize;    // texels of the source
    float radiusFrac;     // corner radius as a share of the half short side
    float border;         // pixels
    float exponent;       // squircle superellipse exponent
    float shadowBlur;     // pixels
    float opacityOpen;
    float opacityClose;
    int shape;            // 0 rect, 1 rounded, 2 circle, 3 pill, 4 squircle
    int content;          // 0 opaque texture, 1 color, 2 ring, 3 premultiplied texture
    int mirror;
    int taps;             // motion blur taps (1 = still)
    int pass;             // 0 layer, 1 shadow
    int footprint;        // supersampling per axis when downscaling (1-4)
    float4 keyColor;      // rgb, a = 1 when the chroma key is on
    float4 keyParams;     // similarity, smoothness, spill, 1 when the source has its own (premultiplied) alpha
    float4 colorAdjust;   // brightness, contrast, saturation, a = 1 when on
};

struct BackgroundUniforms {
    float4 top;
    float4 bottom;
    float2 outputSize;
    int hasImage;
    int pad;
    float4 imageUV;       // cover crop of the image
};

struct VOut {
    float4 position [[position]];
    float2 pixel;
};

// A quad covering the layer over the whole shutter, grown for the shadow and
// for anti-aliasing.
vertex VOut layer_vertex(uint vid [[vertex_id]], constant LayerUniforms &u [[buffer(0)]]) {
    float2 corner = float2(vid & 1, vid >> 1);
    float4 a = u.rectOpen, b = u.rectClose;
    float2 lo = min(a.xy, b.xy);
    float2 hi = max(a.xy + a.zw, b.xy + b.zw);
    float grow = 2.0;
    if (u.pass == 1) {
        grow += u.shadowBlur * 2.0 + max(abs(u.shadowOffset.x), abs(u.shadowOffset.y));
    }
    lo -= grow; hi += grow;
    float2 p = mix(lo, hi, corner);
    VOut o;
    o.pixel = p;
    float2 ndc = p / u.outputSize * 2.0 - 1.0;
    o.position = float4(ndc.x, -ndc.y, 0, 1);
    return o;
}

vertex VOut fullscreen_vertex(uint vid [[vertex_id]], constant BackgroundUniforms &u [[buffer(0)]]) {
    float2 corner = float2(vid & 1, vid >> 1);
    VOut o;
    o.pixel = corner * u.outputSize;
    o.position = float4(corner.x * 2 - 1, 1 - corner.y * 2, 0, 1);
    return o;
}

// Signed distance (pixels, negative inside) from p (relative to the box's
// center) to a shape filling a box of half size h.
float shape_sdf(float2 p, float2 h, int shape, float radiusFrac, float exponent) {
    float m = min(h.x, h.y);
    if (shape == 4) {
        float2 q = abs(p) / h;
        float n = exponent;
        float d = pow(pow(q.x, n) + pow(q.y, n), 1.0 / n) - 1.0;
        return d * m;
    }
    float r = 0;
    if (shape == 1) r = clamp(radiusFrac, 0.0, 1.0) * m;
    if (shape == 2 || shape == 3) r = m;
    if (shape == 2 && abs(h.x - h.y) > 0.5) {
        // An ellipse when the box isn't square.
        float2 q = p / h;
        return (length(q) - 1.0) * m;
    }
    float2 q = abs(p) - (h - r);
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

// Chroma key (distance in CbCr from the key color, as OBS does) and color
// correction. Returns straight alpha.
float4 apply_effects(float4 c, constant LayerUniforms &u) {
    float luma = dot(c.rgb, float3(0.2126, 0.7152, 0.0722));
    if (u.keyColor.a > 0.5) {
        float2 cc = float2(dot(c.rgb, float3(-0.1146, -0.3854, 0.5)), dot(c.rgb, float3(0.5, -0.4542, -0.0458)));
        float3 k = u.keyColor.rgb;
        float2 kc = float2(dot(k, float3(-0.1146, -0.3854, 0.5)), dot(k, float3(0.5, -0.4542, -0.0458)));
        float past = distance(cc, kc) - u.keyParams.x;
        c.a *= pow(saturate(past / max(u.keyParams.y, 1e-4)), 1.5);
        // Take the key's tint out of what's kept near the edge.
        c.rgb = mix(float3(luma), c.rgb, pow(saturate(past / max(u.keyParams.z, 1e-4)), 1.5));
    }
    if (u.colorAdjust.a > 0.5) {
        float3 rgb = (c.rgb - 0.5) * u.colorAdjust.y + 0.5 + u.colorAdjust.x;
        float l = dot(rgb, float3(0.2126, 0.7152, 0.0722));
        c.rgb = clamp(mix(float3(l), rgb, u.colorAdjust.z), 0.0, 1.0);
    }
    return c;
}

// Interleaved gradient noise: decorrelates the taps between neighbouring
// pixels so few taps look smooth instead of banded.
float ign(float2 p) {
    return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715))));
}

// The source sampled over a pixel's footprint (several bilinear taps when the
// source is scaled down, so a 5K screen in a 1080p frame stays crisp without
// shimmering).
float4 sample_area(texture2d<float> tex, sampler s, float2 uv, float2 duv, int n) {
    if (n <= 1) return tex.sample(s, uv);
    float4 acc = 0;
    float inv = 1.0 / float(n);
    for (int j = 0; j < n; j++) {
        for (int i = 0; i < n; i++) {
            float2 o = (float2(i, j) + 0.5) * inv - 0.5;
            acc += tex.sample(s, uv + o * duv);
        }
    }
    return acc * (inv * inv);
}

fragment float4 layer_fragment(VOut in [[stage_in]],
                               constant LayerUniforms &u [[buffer(0)]],
                               texture2d<float> tex [[texture(0)]],
                               sampler s [[sampler(0)]]) {
    int taps = max(u.taps, 1);
    float jitter = taps > 1 ? ign(in.position.xy) : 0.5;
    float4 acc = 0;
    for (int k = 0; k < taps; k++) {
        float t = (float(k) + jitter) / float(taps);
        float4 r = mix(u.rectOpen, u.rectClose, t);
        float opacity = mix(u.opacityOpen, u.opacityClose, t);
        if (r.z < 0.5 || r.w < 0.5 || opacity <= 0.0) continue;
        float2 half_ = r.zw * 0.5;
        float2 center = r.xy + half_;

        if (u.pass == 1) {
            float d = shape_sdf(in.pixel - u.shadowOffset - center, half_, u.shape, u.radiusFrac, u.exponent);
            float blur = max(u.shadowBlur, 1.0);
            float a = 1.0 - smoothstep(-blur, blur, d);
            acc += float4(u.shadowColor.rgb, 1.0) * (a * u.shadowColor.a * opacity);
            continue;
        }

        float2 p = in.pixel - center;
        float d = shape_sdf(p, half_, u.shape, u.radiusFrac, u.exponent);
        float coverage = clamp(0.5 - d, 0.0, 1.0);
        if (coverage <= 0.0) continue;

        float w = coverage * opacity;
        if (u.content == 3) {
            // Premultiplied picture (the pointer).
            float2 local = (in.pixel - r.xy) / r.zw;
            float4 uv = mix(u.uvOpen, u.uvClose, t);
            acc += sample_area(tex, s, uv.xy + local * uv.zw, uv.zw / r.zw, taps > 2 ? 1 : u.footprint) * w;
            continue;
        }
        float4 c;  // straight alpha
        if (u.content == 1) {
            c = u.color;
        } else if (u.content == 2) {
            c = float4(0);  // a ring: only the border shows
        } else {
            float2 local = (in.pixel - r.xy) / r.zw;
            if (u.mirror != 0) local.x = 1.0 - local.x;
            float4 uv = mix(u.uvOpen, u.uvClose, t);
            float2 st = uv.xy + local * uv.zw;
            // One output pixel in source coordinates.
            float2 duv = uv.zw / r.zw;
            c = sample_area(tex, s, st, duv, taps > 2 ? 1 : u.footprint);
            // keyParams.w: the camera was cut out and carries its own alpha.
            if (u.keyParams.w < 0.5) c.a = 1.0;
            else c.rgb = c.a > 0.0 ? saturate(c.rgb / c.a) : float3(0.0);
            c = apply_effects(c, u);
        }
        c.rgb *= c.a;
        if (u.border > 0.0) {
            // Mixed premultiplied: a see-through inside (a click's ring, a
            // keyed camera) would darken the border's edge otherwise.
            float b = clamp(0.5 - (d + u.border), 0.0, 1.0);
            c = mix(u.borderColor, c, b);
        }
        acc += c * w;
    }
    return acc / float(taps);
}

fragment float4 background_fragment(VOut in [[stage_in]],
                                    constant BackgroundUniforms &u [[buffer(0)]],
                                    texture2d<float> image [[texture(0)]],
                                    sampler s [[sampler(0)]]) {
    float2 q = in.pixel / u.outputSize;
    if (u.hasImage != 0) {
        return float4(image.sample(s, u.imageUV.xy + q * u.imageUV.zw).rgb, 1.0);
    }
    // A slightly diagonal gradient with a touch of dither against banding.
    float t = clamp(q.y * 0.85 + q.x * 0.15, 0.0, 1.0);
    float3 c = mix(u.top.rgb, u.bottom.rgb, t);
    c += (ign(in.position.xy) - 0.5) / 255.0;
    return float4(c, 1.0);
}

"""#
