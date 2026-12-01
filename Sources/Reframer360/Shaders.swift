// Metal shaders are compiled at runtime so the project builds with plain `swift build`.
enum Shaders {
    static let source = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 rot;     // camera -> world
    float4 params;    // fov (rad), output aspect, source width, source height
    int4 modes;       // projection, source kind
    float4 lens0;     // dual fisheye: centre x, centre y, radius (px)
    float4 lens1;
    float4x4 lensRot0; // world -> lens coordinates
    float4x4 lensRot1;
    float4 fish;      // half field of view of the image circle (rad)
    float4 crop;      // regular video: crop centre x (% of width), y (% of height, + up), clockwise quarter turns
};

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut vmain(uint vid [[vertex_id]]) {
    float2 p = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    o.uv = p;
    return o;
}

// GoPro MAX .360: two streams stacked (top = L|F|R, bottom = D|B|U), each
// stream W x face, side regions contain the stitch-overlap strips.
// Face selection / rotation follow ffmpeg's v360 "eac" layout.
static float4 gopro_sample(texture2d<float> tex, sampler s, float3 d, float2 srcSize) {
    float3 v = float3(d.x, -d.y, -d.z);            // ffmpeg coords: x right, y down, z forward
    float phi = atan2(v.x, v.z);
    float theta = asin(clamp(v.y, -1.0f, 1.0f));
    int dir;                                          // 0 R, 1 L, 2 U, 3 D, 4 F, 5 B
    float phiNorm;
    if (phi >= -M_PI_4_F && phi < M_PI_4_F) { dir = 4; phiNorm = phi; }
    else if (phi >= -(M_PI_2_F + M_PI_4_F) && phi < -M_PI_4_F) { dir = 1; phiNorm = phi + M_PI_2_F; }
    else if (phi >= M_PI_4_F && phi < M_PI_2_F + M_PI_4_F) { dir = 0; phiNorm = phi - M_PI_2_F; }
    else { dir = 5; phiNorm = phi + (phi > 0.0f ? -M_PI_F : M_PI_F); }
    float thr = atan(cos(phiNorm));
    if (theta > thr) dir = 3;
    else if (theta < -thr) dir = 2;

    float uf, vf;
    switch (dir) {
        case 0:  uf = -v.z / v.x; vf =  v.y / v.x; break;
        case 1:  uf = -v.z / v.x; vf = -v.y / v.x; break;
        case 2:  uf = -v.x / v.y; vf = -v.z / v.y; break;
        case 3:  uf =  v.x / v.y; vf = -v.z / v.y; break;
        case 4:  uf =  v.x / v.z; vf =  v.y / v.z; break;
        default: uf =  v.x / v.z; vf = -v.y / v.z; break;
    }

    int pos; int rot;
    switch (dir) {
        case 0:  pos = 2; rot = 0; break;   // right  -> top right
        case 1:  pos = 0; rot = 0; break;   // left   -> top left
        case 2:  pos = 5; rot = 3; break;   // up     -> bottom right, 270
        case 3:  pos = 3; rot = 3; break;   // down   -> bottom left, 270
        case 4:  pos = 1; rot = 0; break;   // front  -> top middle
        default: pos = 4; rot = 1; break;   // back   -> bottom middle, 90
    }
    float tmp;
    if (rot == 1)      { tmp = uf; uf = -vf; vf = tmp; }
    else if (rot == 2) { uf = -uf; vf = -vf; }
    else if (rot == 3) { tmp = -uf; uf = vf; vf = tmp; }

    float u = clamp(M_2_PI_F * atan(uf) + 0.5f, 0.0f, 1.0f);
    float w = clamp(M_2_PI_F * atan(vf) + 0.5f, 0.0f, 1.0f);
    int col = pos % 3;
    int row = pos / 3;

    float face = srcSize.y * 0.5f;                  // 1344
    float region = (srcSize.x - face) * 0.5f;       // 1376
    float ex = region - face;                        // 32 px of extra overlap per side region
    float2 inv = 1.0f / srcSize;
    float fx = u * face;
    float fy = clamp(w * face, 0.5f, face - 0.5f) + float(row) * face;

    if (col == 1) {
        float x = clamp(region + fx, region + 0.5f, region + face - 0.5f);
        return tex.sample(s, float2(x, fy) * inv);
    }
    float base = (col == 0) ? 0.0f : region + face;
    float x;
    if (ex <= 0.0f) {
        x = base + fx;
    } else {
        float L = face * 0.5f - 1.5f * ex;           // 624
        if (fx < L) {
            x = base + fx;
        } else if (fx >= L + 3.0f * ex) {
            x = base + fx + ex;
        } else {
            // blend the two lenses' overlap strips across the stitch line
            float t = (fx - L) / (3.0f * ex);
            float a = base + L + t * 2.0f * ex;
            float b = base + L + 2.0f * ex + t * 2.0f * ex;
            float4 ca = tex.sample(s, float2(a, fy) * inv);
            float4 cb = tex.sample(s, float2(b, fy) * inv);
            return mix(ca, cb, t);
        }
    }
    x = clamp(x, base + 0.5f, base + region - 0.5f);
    return tex.sample(s, float2(x, fy) * inv);
}

// Insta360 dual fisheye: equidistant model, both lenses blended across the overlap.
static float2 fisheye_px(float3 l, float th, float halfFov, float4 lens) {
    float rho = length(l.xy);
    float2 un = rho > 1e-6f ? l.xy / rho : float2(0.0, 0.0);
    return lens.xy + lens.z * (th / halfFov) * float2(un.x, -un.y);
}

static float4 dualfish_sample(texture2d<float> tex, sampler s, float3 d, float2 srcSize, constant Uniforms &u) {
    float halfFov = u.fish.x;
    float3 l0 = normalize((u.lensRot0 * float4(d, 0.0f)).xyz);
    float3 l1 = normalize((u.lensRot1 * float4(d, 0.0f)).xyz);
    float th0 = acos(clamp(-l0.z, -1.0f, 1.0f));
    float th1 = acos(clamp(-l1.z, -1.0f, 1.0f));
    bool v0 = th0 < halfFov;
    bool v1 = th1 < halfFov;
    float2 inv = 1.0f / srcSize;
    float4 c0 = v0 ? tex.sample(s, fisheye_px(l0, th0, halfFov, u.lens0) * inv) : float4(0.0);
    float4 c1 = v1 ? tex.sample(s, fisheye_px(l1, th1, halfFov, u.lens1) * inv) : float4(0.0);
    if (!v0 && !v1) return float4(0.0, 0.0, 0.0, 1.0);
    if (!v1) return c0;
    if (!v0) return c1;
    float band = max(halfFov - M_PI_2_F, 0.001f);
    float t = smoothstep(M_PI_2_F - band, M_PI_2_F + band, th0);
    return mix(c0, c1, t);
}

// Regular video stored sideways (phone rotation flag): upright pixel -> stored pixel.
static float2 upright_to_stored(float2 p, float2 L, int turns) {
    if (turns == 1) return float2(p.y, L.x - p.x);          // shown rotated 90° clockwise
    if (turns == 2) return float2(L.x - p.x, L.y - p.y);
    if (turns == 3) return float2(L.y - p.y, p.x);          // shown rotated 90° counter-clockwise
    return p;
}

static float4 equirect_sample(texture2d<float> tex, sampler s, float3 d) {
    float lon = atan2(d.x, -d.z);
    float lat = asin(clamp(d.y, -1.0f, 1.0f));
    float2 uv = float2(lon / (2.0f * M_PI_F) + 0.5f, 0.5f - lat / M_PI_F);
    return tex.sample(s, uv);
}

fragment float4 fmain(VOut in [[stage_in]],
                      texture2d<float> tex [[texture(0)]],
                      constant Uniforms &u [[buffer(0)]]) {
    constexpr sampler sc(address::clamp_to_edge, filter::linear);
    constexpr sampler sr(s_address::repeat, t_address::clamp_to_edge, filter::linear);
    float2 ndc = in.uv * 2.0f - 1.0f;               // x right, y up
    float fov = u.params.x;
    float aspect = u.params.y;
    float2 srcSize = u.params.zw;
    int proj = u.modes.x;
    int src = u.modes.y;

    int turns = (src == 2) ? int(u.crop.z) : 0;
    float2 L = (turns % 2 == 1) ? srcSize.yx : srcSize;   // upright size of a regular video

    if (src == 2 && proj != 3) {
        // Regular video: a crop window (see FlatCrop in Models.swift for the same rules).
        float sw = L.x, sh = L.y;
        float ch = clamp(fov * 57.2957795f, 10.0f, 100.0f) * 0.01f * sh;
        float cw = ch * aspect;
        if (cw > sw) { cw = sw; ch = cw / aspect; }
        float cx = clamp(sw * (0.5f + u.crop.x * 0.01f), cw * 0.5f, sw - cw * 0.5f);
        float cy = clamp(sh * (0.5f - u.crop.y * 0.01f), ch * 0.5f, sh - ch * 0.5f);
        float2 p = float2(cx + ndc.x * cw * 0.5f, cy - ndc.y * ch * 0.5f);
        return float4(tex.sample(sc, upright_to_stored(p, L, turns) / srcSize).rgb, 1.0);
    }

    if (src == 2 || proj == 3) {
        float srcAspect = L.x / L.y;
        float2 q = ndc;
        if (aspect > srcAspect) q.x *= aspect / srcAspect; else q.y *= srcAspect / aspect;
        if (fabs(q.x) > 1.0f || fabs(q.y) > 1.0f) return float4(0.0, 0.0, 0.0, 1.0);
        float2 uv = float2(q.x * 0.5f + 0.5f, 0.5f - q.y * 0.5f);
        return float4(tex.sample(sc, upright_to_stored(uv * L, L, turns) / srcSize).rgb, 1.0);
    }

    float3 d;
    if (proj == 0) {
        float t = tan(fov * 0.5f);
        d = normalize(float3(ndc.x * t * aspect, ndc.y * t, -1.0f));
    } else if (proj == 1) {
        float2 p = float2(ndc.x * aspect, ndc.y) * (2.0f * tan(fov * 0.25f));
        float r = length(p);
        float th = 2.0f * atan(r * 0.5f);
        float2 dxy = r > 1e-6f ? p / r : float2(0.0, 1.0);
        d = float3(sin(th) * dxy.x, -cos(th), -sin(th) * dxy.y);
    } else {
        float lon = ndc.x * M_PI_F;
        float lat = ndc.y * M_PI_2_F;
        d = float3(cos(lat) * sin(lon), sin(lat), -cos(lat) * cos(lon));
    }
    d = normalize((u.rot * float4(d, 0.0f)).xyz);
    float4 c;
    if (src == 0) c = gopro_sample(tex, sc, d, srcSize);
    else if (src == 3) c = dualfish_sample(tex, sc, d, srcSize, u);
    else c = equirect_sample(tex, sr, d);
    return float4(c.rgb, 1.0);
}
"""
}
