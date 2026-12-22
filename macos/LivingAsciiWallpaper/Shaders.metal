#include <metal_stdlib>
using namespace metal;

constant float PI = 3.14159265359f;
constant float TAU = 6.28318530718f;
constant int SEG = 7;
constant float INV_SEG = 1.0f / 7.0f;
constant float DPHI = (0.09f * 6.28318530718f) / 7.0f;
constant float HALF_DPHI = 0.5f * DPHI;
constant float CD = 0.99673469682f; // cos(DPHI)
constant float SD = 0.08074617118f; // sin(DPHI)

// Exact ((i + 0.5) / 7)^1.1 and (i / 7)^1.1 matching src/field.js
constant float POW_MID[7] = {
    0.054865314f, 0.183576228f, 0.321588055f, 0.464899621f,
    0.611948361f, 0.761869191f, 0.914122713f
};
constant float POW_VERT[8] = {
    0.000000000f, 0.117497978f, 0.251640119f, 0.392669967f,
    0.538022703f, 0.686614676f, 0.837760070f, 1.000000000f
};

constant half2 STROKE_DIM_H[4] = {
    half2(1.15h, 0.52h),
    half2(1.50h, 0.75h),
    half2(1.55h, 1.05h),
    half2(1.55h, 1.32h)
};

inline float glMod(float x, float y) {
    return x - y * floor(x / y);
}

inline float2 glMod2(float2 x, float2 y) {
    return x - y * floor(x / y);
}

inline float luma709(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

// ============================================================================
// 1. Map Derivation Kernels (src/maps.js)
// ============================================================================

struct BlurUniforms {
    int2 size;
    int2 axis;
    int radius;
    int _pad0;
    int _pad1;
    int _pad2;
    float weights[44]; // MAX_BLUR_RADIUS + 1 = 43, padded to 44
};

kernel void lumaKernel(
    texture2d<float, access::read> tSrc [[texture(0)]],
    texture2d<float, access::write> tDst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tDst.get_width() || gid.y >= tDst.get_height()) return;
    float3 srgb = tSrc.read(gid).rgb;
    float luma = luma709(srgb);
    float3 lin = pow(max(srgb, 0.0f), float3(2.2f));
    tDst.write(float4(luma, lin.x, lin.y, lin.z), gid);
}

kernel void blur1DKernel(
    texture2d<float, access::read> tSrc [[texture(0)]],
    texture2d<float, access::write> tDst [[texture(1)]],
    constant BlurUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int2 p = int2(gid);
    if (p.x >= u.size.x || p.y >= u.size.y) return;
    int2 maxCoord = u.size - int2(1);
    float4 acc = tSrc.read(uint2(p)) * u.weights[0];
    for (int i = 1; i <= u.radius; i++) {
        int2 off = u.axis * i;
        int2 pPos = clamp(p + off, int2(0), maxCoord);
        int2 pNeg = clamp(p - off, int2(0), maxCoord);
        acc += (tSrc.read(uint2(pPos)) + tSrc.read(uint2(pNeg))) * u.weights[i];
    }
    tDst.write(acc, gid);
}

// Top-down Metal texture: y-1 is ABOVE, y+1 is BELOW -> gy_up = (fine(y-1) - fine(y+1)) * 0.5
kernel void gradKernel(
    texture2d<float, access::read> tFine [[texture(0)]],
    texture2d<float, access::write> tDst [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = tDst.get_width();
    uint h = tDst.get_height();
    if (gid.x >= w || gid.y >= h) return;
    if (gid.x < 1 || gid.x >= w - 1 || gid.y < 1 || gid.y >= h - 1) {
        tDst.write(float4(0.0f), gid);
        return;
    }
    float gx = (tFine.read(uint2(gid.x + 1, gid.y)).r - tFine.read(uint2(gid.x - 1, gid.y)).r) * 0.5f;
    float gy = (tFine.read(uint2(gid.x, gid.y - 1)).r - tFine.read(uint2(gid.x, gid.y + 1)).r) * 0.5f;
    tDst.write(float4(gx * gx, gy * gy, gx * gy, 0.0f), gid);
}

kernel void packMapsKernel(
    texture2d<float, access::read> tRidge [[texture(0)]],
    texture2d<float, access::read> tClump [[texture(1)]],
    texture2d<float, access::read> tTensor [[texture(2)]],
    texture2d<float, access::write> tDst [[texture(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tDst.get_width() || gid.y >= tDst.get_height()) return;
    float ridge = tRidge.read(gid).r;
    float clump = tClump.read(gid).r;
    float3 j = tTensor.read(gid).rgb;
    float tr = j.x + j.y + 1e-9f;
    float vx = -(j.x - j.y) / tr;
    float vy = -(2.0f * j.z) / tr;
    tDst.write(float4(ridge, clump, vx, vy), gid);
}

// ============================================================================
// 2. Precomputation Kernels (src/field.js)
// ============================================================================

struct BakeNoiseUniforms {
    float2 noiseSize;
    float rqYMin;
    float rqYRange;
};

inline float noiseHash(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

inline float pnoise(float2 p, float2 per) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    float a = noiseHash(glMod2(i, per));
    float b = noiseHash(glMod2(i + float2(1.0f, 0.0f), per));
    float c = noiseHash(glMod2(i + float2(0.0f, 1.0f), per));
    float d = noiseHash(glMod2(i + float2(1.0f, 1.0f), per));
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

inline float pfbm(float2 p, float2 per) {
    float s = 0.0f;
    float a = 0.5f;
    for (int i = 0; i < 4; i++) {
        s += a * pnoise(p, per);
        p *= 2.0f;
        per *= 2.0f;
        a *= 0.5f;
    }
    return s / 0.9375f;
}

kernel void bakeNoiseKernel(
    texture2d<half, access::write> tNoise [[texture(0)]],
    constant BakeNoiseUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tNoise.get_width() || gid.y >= tNoise.get_height()) return;
    float2 uv = (float2(gid) + 0.5f) / u.noiseSize;
    float rqY = u.rqYMin + uv.y * u.rqYRange;
    float sunRaw = pfbm(float2(uv.x * 2.0f, rqY * 1.3f + 5.1f), float2(2.0f, 1000.0f));
    float sub = pfbm(float2(uv.x * 4.0f, rqY * 2.2f), float2(4.0f, 1000.0f)) * 2.0f - 1.0f;
    float gustNoise = 0.5f + 0.9f * pfbm(float2(uv.x * 8.0f, rqY * 4.0f), float2(8.0f, 1000.0f));
    tNoise.write(half4(half(sunRaw), half(sub), half(gustNoise), 1.0h), gid);
}

struct BakeNormalUniforms {
    float2 mapSize;
    float2 px;
    float4 l0; // xyz = normalized baseline light dir
};

kernel void bakeNormalKernel(
    texture2d<float, access::sample> tMap [[texture(0)]],
    texture2d<half, access::write> tNormal [[texture(1)]],
    constant BakeNormalUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tNormal.get_width() || gid.y >= tNormal.get_height()) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / u.mapSize;
    float4 l = tMap.sample(s, uv - float2(u.px.x, 0.0f));
    float4 r = tMap.sample(s, uv + float2(u.px.x, 0.0f));
    // Top-down Metal texture: +v is DOWN (below), -v is UP (above)
    float4 d = tMap.sample(s, uv + float2(0.0f, u.px.y));
    float4 up = tMap.sample(s, uv - float2(0.0f, u.px.y));
    float3 N = normalize(float3(
        (l.r - r.r) * 7.0f + (l.g - r.g) * 2.5f,
        (d.r - up.r) * 7.0f + (d.g - up.g) * 2.5f,
        1.0f
    ));
    float invDenom = 1.0f / (0.3f + max(dot(N, u.l0.xyz), 0.0f));
    tNormal.write(half4(half3(N), half(invDenom)), gid);
}

struct RelightUniforms {
    float4 sunDir; // xyz = normalized sun direction
};

kernel void relightKernel(
    texture2d<half, access::read> tNormal [[texture(0)]],
    texture2d<half, access::write> tRelight [[texture(1)]],
    constant RelightUniforms& u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= tRelight.get_width() || gid.y >= tRelight.get_height()) return;
    float4 nd = float4(tNormal.read(gid));
    float rel = clamp((0.3f + max(dot(nd.xyz, u.sunDir.xyz), 0.0f)) * nd.w, 0.5f, 2.0f);
    tRelight.write(half4(half(mix(1.0f, rel, 0.7f)), 0.0h, 0.0h, 1.0h), gid);
}

// ============================================================================
// 3. Strand & Ground Rendering Shaders + GPU Visibility Cull (src/field.js)
// ============================================================================

struct FieldUniforms {
    float2 res;
    float2 invRes;
    float t;
    float amp;
    float lean;
    float rqYMin;
    float invRqYRange;
    float sunVOff;
    float _pad0;
    float _pad1;
    float4 halfVec; // xyz
    float4 sheen;   // xyz
    float2 sunU;
    float2 sunV;
};

struct StrandOut {
    float4 position [[position]];
    float2 restUv;
    float2 dir;
    float s;
    float side;
    float gust;
};

struct StrandIdOut {
    float4 position [[position]];
    uint instId [[flat]];
};

inline StrandOut evalStrandVertex(
    float2 aStrand,
    float4 aGeom,
    float4 aStatic,
    float2 aRq,
    texture2d<half, access::sample> tNoise,
    constant FieldUniforms& u
) {
    constexpr sampler noiseSampler(
        coord::normalized,
        s_address::repeat,
        t_address::clamp_to_edge,
        filter::linear
    );

    float noiseV = (aRq.y - u.rqYMin) * u.invRqYRange;
    float sub = float(tNoise.sample(noiseSampler, float2(aRq.x * 0.55f - 2.0f * u.t, noiseV), level(0.0f)).g);
    float gustNoise = float(tNoise.sample(noiseSampler, float2(aRq.x * 0.5f - u.t, noiseV), level(0.0f)).b);
    float gust = smoothstep(0.25f, 0.9f, (0.5f + 0.5f * sin(TAU * 1.6f * aRq.x - TAU * 3.0f * u.t)) * gustNoise);
    float amp = (1.05f + 0.6f * gust) * u.amp;
    float own = 0.12f * sin(TAU * 6.0f * u.t + aStatic.z) + 0.06f * sin(TAU * 9.0f * u.t + aStatic.z * 1.7f);

    int seg = int(aStrand.y + 0.5f);
    float sHere = aStrand.y * INV_SEG;
    float base = aStatic.x;
    float curl = aStatic.y;
    float stepLen = aGeom.z;
    float phi0 = TAU * (1.25f * aRq.x + 0.3f * aRq.y) - TAU * 3.0f * u.t + 2.0f * sub;
    float baseHeading = 0.38f * sub + u.lean;

    float2 pos = aGeom.xy;
    float ws = sin(phi0 + HALF_DPHI);
    float wc = cos(phi0 + HALF_DPHI);
    float raMid = base + curl * (0.5f * INV_SEG);
    float raStep = curl * INV_SEG;
    for (int i = 0; i < SEG; i++) {
        if (i >= seg) break;
        float bend = clamp((0.62f * ws + baseHeading) * amp + own, -1.45f, 1.45f) * POW_MID[i];
        float ang = raMid + bend;
        pos += float2(cos(ang), sin(ang)) * stepLen;
        float nws = ws * CD + wc * SD;
        wc = wc * CD - ws * SD;
        ws = nws;
        raMid += raStep;
    }

    float waveHere = sin(phi0 + (0.09f * TAU) * sHere);
    float bendHere = clamp((0.62f * waveHere + baseHeading) * amp + own, -1.45f, 1.45f) * POW_VERT[seg];
    float restHere = base + curl * sHere;
    float angHere = restHere + bendHere;

    // Closed-form Dirichlet sum of rest-pose segments
    float halfSpan = 0.5f * curl * sHere;
    float halfD = 0.5f * raStep;
    float gain = abs(halfD) > 1e-5f ? sin(halfSpan) / sin(halfD) : float(seg);
    float midAng = base + halfSpan;
    float2 rest = aGeom.xy + float2(cos(midAng), sin(midAng)) * (gain * stepLen);

    float2 dir = float2(cos(angHere), sin(angHere));
    float2 rdir = float2(cos(restHere), sin(restHere));
    float side = aGeom.w * (1.0f - 0.85f * sHere) * aStrand.x;
    pos += float2(-dir.y, dir.x) * side;
    rest += float2(-rdir.y, rdir.x) * side;

    StrandOut out;
    // Convert Y-up rest pixel coords to top-down Metal texture UV
    out.restUv = float2(rest.x * u.invRes.x, 1.0f - rest.y * u.invRes.y);
    out.dir = dir;
    out.s = sHere;
    out.side = aStrand.x;
    out.gust = gust;
    // Metal NDC is Y-up [-1, +1] and depth is [0, 1]; aStatic.w is in [0.05, 0.90]
    out.position = float4(pos * u.invRes * 2.0f - 1.0f, aStatic.w, 1.0f);
    return out;
}

vertex StrandOut strandVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device float2* aStrandBuf [[buffer(0)]],
    const device float4* aGeomBuf [[buffer(1)]],
    const device float4* aStaticBuf [[buffer(2)]],
    const device float2* aRqBuf [[buffer(3)]],
    constant FieldUniforms& u [[buffer(4)]],
    texture2d<half, access::sample> tNoise [[texture(0)]]
) {
    return evalStrandVertex(aStrandBuf[vid], aGeomBuf[iid], aStaticBuf[iid], aRqBuf[iid], tNoise, u);
}

fragment half4 strandColorFragment(
    StrandOut in [[stage_in]],
    constant FieldUniforms& u [[buffer(0)]],
    texture2d<float, access::sample> tImg [[texture(0)]],
    texture2d<half, access::sample> tRelight [[texture(1)]],
    texture2d<half, access::sample> tNoise [[texture(2)]]
) {
    constexpr sampler imgSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler noiseSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);

    float s = clamp(in.s, 0.0f, 1.0f);
    float3 c = pow(max(tImg.sample(imgSampler, in.restUv).rgb, 0.0f), float3(2.2f));
    float rel = float(tRelight.sample(linSampler, in.restUv).r);
    // Convert top-down Metal fragCoord to Y-up gl_FragCoord
    float2 fragCoordUp = float2(in.position.x, u.res.y - in.position.y);
    float2 sunUv = float2(dot(fragCoordUp, u.sunU) - u.t, dot(fragCoordUp, u.sunV) + u.sunVOff);
    float sun = smoothstep(0.32f, 0.72f, float(tNoise.sample(noiseSampler, sunUv).r));

    c *= mix(0.72f, 1.18f, pow(s, 0.6f)) * (1.0f - 0.22f * in.side * in.side) * rel
         * mix(float3(0.74f, 0.84f, 0.72f), float3(1.25f, 1.2f, 0.98f), sun);

    float th = (dot(in.dir, u.halfVec.xy) + 0.55f * u.halfVec.z) * rsqrt(dot(in.dir, in.dir) + 0.3025f);
    float x = max(0.0f, 1.0f - th * th);
    float x2 = x * x;
    float x4 = x2 * x2;
    float x8 = x4 * x4;
    float x16 = x8 * x8;
    float glint = (x16 * x16 * x2 * x) * smoothstep(0.2f, 1.0f, s);
    float3 lightCol = float3(1.0f, 0.94f, 0.7f) * (0.35f + 0.65f * sun);
    c += lightCol * glint * (0.25f + 0.6f * in.gust) * (0.3f + (c.r + c.g + c.b) * 2.0f);
    c += u.sheen.xyz * (in.gust * sun * s * 0.6f);
    return half4(half3(c), 1.0h);
}

fragment half4 strandDirFragment(StrandOut in [[stage_in]]) {
    float w = 0.4f + clamp(in.s, 0.0f, 1.0f);
    float2 d2 = float2(in.dir.x * in.dir.x - in.dir.y * in.dir.y, 2.0f * in.dir.x * in.dir.y) * w;
    return half4(half(d2.x), half(d2.y), half(w), 1.0h);
}

struct GroundOut {
    float4 position [[position]];
    float2 uv;
};

vertex GroundOut groundVertex(uint vid [[vertex_id]]) {
    // Fullscreen triangle covering NDC [-1, 1] x [-1, 1] at z = 0.999
    float2 pos = float2(vid == 1 ? 3.0f : -1.0f, vid == 2 ? 3.0f : -1.0f);
    GroundOut out;
    out.position = float4(pos, 0.999f, 1.0f);
    // NDC (-1,+1) top-left -> UV (0,0); NDC (+1,-1) bottom-right -> UV (1,1)
    out.uv = float2(pos.x * 0.5f + 0.5f, 0.5f - pos.y * 0.5f);
    return out;
}

fragment half4 groundFragment(
    GroundOut in [[stage_in]],
    constant FieldUniforms& u [[buffer(0)]],
    texture2d<float, access::sample> tImg [[texture(0)]],
    texture2d<half, access::sample> tNoise [[texture(1)]]
) {
    constexpr sampler imgSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    constexpr sampler noiseSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear);

    float2 fragCoordUp = float2(in.position.x, u.res.y - in.position.y);
    float2 sunUv = float2(dot(fragCoordUp, u.sunU) - u.t, dot(fragCoordUp, u.sunV) + u.sunVOff);
    float sun = smoothstep(0.32f, 0.72f, float(tNoise.sample(noiseSampler, sunUv).r));
    float3 c = pow(max(tImg.sample(imgSampler, in.uv, level(1.5f)).rgb, 0.0f), float3(2.2f)) * 0.62f
               * mix(float3(0.74f, 0.84f, 0.72f), float3(1.25f, 1.2f, 0.98f), sun);
    return half4(half3(c), 1.0h);
}

// GPU visibility culling passes
vertex StrandIdOut strandIdVertex(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    const device float2* aStrandBuf [[buffer(0)]],
    const device float4* aGeomBuf [[buffer(1)]],
    const device float4* aStaticBuf [[buffer(2)]],
    const device float2* aRqBuf [[buffer(3)]],
    constant FieldUniforms& u [[buffer(4)]],
    texture2d<half, access::sample> tNoise [[texture(0)]]
) {
    StrandOut s = evalStrandVertex(aStrandBuf[vid], aGeomBuf[iid], aStaticBuf[iid], aRqBuf[iid], tNoise, u);
    StrandIdOut out;
    out.position = s.position;
    out.instId = iid + 1;
    return out;
}

fragment uint strandIdFragment(StrandIdOut in [[stage_in]]) {
    return in.instId;
}

kernel void cullVisibilityKernel(
    texture2d<uint, access::read> tId [[texture(0)]],
    device atomic_uint* visMask [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint2 p = gid * 2;
    if (p.x >= tId.get_width() || p.y >= tId.get_height()) return;
    uint id = tId.read(p).r;
    if (id > 0) {
        atomic_fetch_or_explicit(&visMask[id >> 5], 1u << (id & 31u), memory_order_relaxed);
    }
}

// ============================================================================
// 4. Single-Pass ASCII Reduction & Packing Compute Kernel (src/ascii.js)
// ============================================================================

// The legacy density ramp starts with a space. Follow its stroke angle with
// a dash, colon or dot when rendering text, including previously cached cells.
inline uint textGlyph(uint index, uint angle) {
    if (index != 0u) return min(index, 41u);
    uint fromHorizontal = min(angle, 255u - angle);
    return fromHorizontal < 32u ? 3u : (fromHorizontal >= 96u ? 2u : 1u);
}

// Preserve the cell colour wherever there is room for a light stroke.
// Close to white, give the background just enough headroom for the stroke.
inline void ensureTextContrast(thread float3& ink, thread float3& base) {
    float brightness = luma709(base);
    float minimum = mix(0.11f, 0.06f, brightness);
    float deficit = minimum - luma709(ink - base);
    if (deficit <= 0.0f) return;
    // Compress just the highlights so neighbouring whites retain their gradation.
    base -= min(deficit, 0.70f * max(0.0f, brightness - 0.90f));
    ink = saturate(ink + max(0.0f, minimum - luma709(ink - base)));
    base = saturate(base - max(0.0f, minimum - luma709(ink - base)));
}

// Six bits index the atlas. The top two distinguish matched light and dark strokes.
constant uint glyphBits = 63u;
constant uint lightStroke = 64u;
constant uint darkStroke = 128u;
// The remaining tag marks new density-ramp cells. Untagged cells retain the legacy RGB layout.
constant uint densityStroke = 192u;
constant uint glyphCount = 42u;
constant uint cellSamples = 35u;

struct CellLuma {
    float samples[cellSamples];
    float sum;
    float squared;
};

// Fit the actual 5x7 font footprint only where it explains a strong local edge.
// The thresholds keep smooth painted regions on the directional density ramp.
inline uint matchGlyph(thread const CellLuma& cell, constant half* templates) {
    float norm = sqrt(max(0.0f, cell.squared - cell.sum * cell.sum / float(cellSamples)));
    if (norm <= 0.32f) return 0u;
    float score = 0.0f;
    uint choice = 0u;
    for (uint g = 1u; g < glyphCount; ++g) {
        float projection = 0.0f;
        for (uint i = 0u; i < cellSamples; ++i) {
            projection += cell.samples[i] * float(templates[g * cellSamples + i]);
        }
        float fit = abs(projection) * (projection < 0.0f ? 0.86f : 1.0f);
        // Prefer single straight strokes over #, @ and the heaviest row of the atlas.
        if (g == 8u || g == 9u || g >= 34u) fit *= 0.83f;
        if (g == 3u || g == 12u || g == 14u || g == 16u || g == 17u) fit *= 1.22f;
        if (fit > score) {
            score = fit;
            choice = g | (projection < 0.0f ? darkStroke : lightStroke);
        }
    }
    return score > max(0.47f, 0.60f * norm) ? choice : 0u;
}

inline half3 glyphTone(half3 mean, half3 ink, half luminance, half mask, uint code) {
    code &= ~glyphBits;
    half3 paper = mean * 0.991h;
    half3 light = max((ink - mean) * 0.99h, half3(0.097h + 0.013h * luminance));
    half limit = mix(0.33h, 0.13h, smoothstep(0.55h, 0.85h, luminance));
    half3 stroke = min(light, min(1.0h - paper, half3(limit)));
    if (code == darkStroke) stroke = -min(paper * 0.39h, half3(0.23h));
    else if (code == lightStroke) stroke = min(half3(0.285h), 1.0h - paper);
    return paper + stroke * mask;
}

inline void cellColours(float3 colour, float2 centre, float glyphBoost, float highlightBoost,
                        thread float3& ink, thread float3& mean) {
    float luma = luma709(colour);
    float2 radius = (centre - 0.5f) * float2(1.15f, 0.85f);
    float vignette = 1.0f - 0.22f * pow(saturate(dot(radius, radius) * 2.4f), 1.6f);
    mean = colour * (0.82f + 0.17f * smoothstep(0.15f, 0.7f, luma));
    float boost = mix(glyphBoost, highlightBoost, smoothstep(0.2f, 0.7f, luma));
    ink = colour * min(boost, 1.0f / max(max(colour.r, colour.g), max(colour.b, 1e-4f)));
    float shoulder = smoothstep(0.75f, 1.0f, max(ink.r, max(ink.g, ink.b)));
    ink = mix(ink, luma709(ink) * float3(1.04f, 1.0f, 0.82f), 0.35f * shoulder);
    ink = saturate(ink * vignette);
    mean *= vignette;
    ensureTextContrast(ink, mean);
}

static inline void packAsciiCell(
    uint2 gid,
    float3 lin,
    float conf,
    float theta,
    float bin,
    float2 cellCenter,
    float sat,
    float glyphBoost,
    float highlightBoost,
    uint matched,
    texture2d<float, access::write> tPacked
) {
    float3 c = pow(max(lin, 0.0f), float3(1.0f / 2.2f));
    c = clamp(mix(float3(luma709(c)), c, 1.2f) * 1.06f, 0.0f, 1.0f);
    c = mix(float3(luma709(c)), c, sat);

    float v = smoothstep(0.0f, 0.8f, luma709(c));
    int idx;
    if (conf > 0.3f && v > 0.03f) {
        int weight = v < 0.12f ? 0 : (v < 0.35f ? 1 : (v < 0.65f ? 2 : 3));
        idx = 10 + weight * 8 + int(bin);
    } else {
        idx = int(clamp(floor(pow(v, 1.3f) * 10.0f), 0.0f, 9.0f));
    }

    float thetaNorm = clamp(theta / PI, 0.0f, 1.0f);
    uint angle = uint(rint(thetaNorm * 255.0f));
    uint code = matched != 0u ? matched : (textGlyph(uint(idx), angle) | densityStroke);
    float3 ink, mean;
    cellColours(c, cellCenter, glyphBoost, highlightBoost, ink, mean);
    tPacked.write(float4(ink, float(code) / 255.0f), uint2(gid.x * 2, gid.y));
    tPacked.write(float4(mean, thetaNorm), uint2(gid.x * 2 + 1, gid.y));
}

struct AsciiReduceUniforms {
    uint cols;
    uint rows;
    float2 invRes;
    float2 cell;
    float scale;
    float sat;
    float glyphBoost;
    float highlightBoost;
};

kernel void asciiReducePackKernel(
    texture2d<half, access::sample> tColor [[texture(0)]],
    texture2d<half, access::sample> tDir [[texture(1)]],
    texture2d<float, access::write> tPacked [[texture(2)]],
    constant AsciiReduceUniforms& u [[buffer(0)]],
    constant half* templates [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.cols || gid.y >= u.rows) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 cellOrigin = float2(gid) * u.cell;
    float3 sum = float3(0.0f);
    float3 mxCol = float3(0.0f);
    float3 dir = float3(0.0f);
    CellLuma cell = {};

    for (int y = 0; y < 7; y++) {
        for (int x = 0; x < 5; x++) {
            float2 uv = (cellOrigin + (float2(float(x), float(y)) + 0.5f) * u.scale) * u.invRes;
            float3 c = clamp(float3(tColor.sample(s, uv).rgb), 0.0f, 16.0f);
            sum += c;
            mxCol = max(mxCol, c);
            float value = luma709(c);
            cell.samples[5 * y + x] = value;
            cell.sum += value;
            cell.squared += value * value;
            dir += float3(tDir.sample(s, uv).rgb);
        }
    }

    float coh = dir.z > 1e-4f ? length(dir.xy) / dir.z : 0.0f;
    float cover = dir.z * (1.0f / 35.0f);
    float theta = dir.z > 1e-4f ? glMod(0.5f * atan2(dir.y, dir.x), PI) : 0.0f;
    float bin = glMod(floor(theta * (8.0f / PI) + 0.5f), 8.0f);
    float conf = clamp(coh * smoothstep(0.15f, 0.6f, cover), 0.0f, 1.0f);

    // Grass is sampled in linear light. Keep just a small share of the brightest blade.
    float3 lin = mix(sum / float(cellSamples), mxCol, 0.045f);
    float2 center = (cellOrigin + 0.5f * u.cell) * u.invRes;
    packAsciiCell(gid, lin, conf, theta, bin, center, u.sat, u.glyphBoost, u.highlightBoost,
                  matchGlyph(cell, templates), tPacked);
}

// ============================================================================
// 4b. Static-Image Seamless Looping Effect Reduction Kernel (breeze)
// ============================================================================

struct EffectReduceUniforms {
    uint   cols;
    uint   rows;
    float2 invRes;
    float2 cell;
    float  scale;
    float  t;           // normalized seamless phase in [0, 1)
    float  windRad;     // dominant flow angle (rad)
    float  lightRad;    // baseline light angle (rad)
    float  aspect;      // W / H
    float  amp;         // intensity (default 1.0)
    float  sat;
    float  glyphBoost;
    float  highlightBoost;
};

struct BreezeEval {
    float2 dispUv;
    float  crestSheen;
    float  dTheta;
    float  flex;
};

static inline BreezeEval evalBreeze(
    float2 uv,
    float2 wDir,
    float2 wPerp,
    constant EffectReduceUniforms& u,
    texture2d<float, access::sample> tMaps,
    sampler s,
    float phase
) {
    float2 p = float2(uv.x * u.aspect, uv.y);
    float along = dot(p, wDir);
    float across = dot(p, wPerp);

    // Strictly periodic with exact period 1.0 in phase (integer multiples of per)
    float gust1 = pfbm(
        float2(along * 1.4f - 2.0f * phase, across * 1.1f + 0.18f * sin(TAU * phase)),
        float2(2.0f, 2.0f)
    );
    float gust2 = pfbm(
        float2(along * 3.2f - 4.0f * phase, across * 2.6f + 0.25f * cos(TAU * phase)),
        float2(4.0f, 4.0f)
    );
    float swell = 0.5f + 0.5f * sin(TAU * (along * 0.9f - 2.0f * phase));

    float4 maps = tMaps.sample(s, uv);
    float ridge = maps.r;
    float coh = length(maps.ba * 2.0f - 1.0f);
    float flex = mix(0.32f, 1.0f, smoothstep(0.08f, 0.78f, 0.55f * ridge + 0.45f * coh));

    float ampUv = 0.015f * u.amp * flex;
    float2 dispUv = (wDir * ((gust1 - 0.45f) * 0.85f + (swell - 0.5f) * 0.55f)
                   + wPerp * ((gust2 - 0.5f) * 0.55f)) * ampUv;
    float crestSheen = smoothstep(0.32f, 0.85f, gust1 * 0.60f + swell * 0.40f) * flex;
    float dTheta = ((gust1 - 0.5f) * 0.44f + (gust2 - 0.5f) * 0.22f) * flex * u.amp;

    return BreezeEval{ dispUv, crestSheen, dTheta, flex };
}

kernel void breezeReducePackKernel(
    texture2d<float, access::sample> tImg [[texture(0)]],
    texture2d<float, access::sample> tMaps [[texture(1)]],
    texture2d<float, access::write> tPacked [[texture(2)]],
    constant EffectReduceUniforms& u [[buffer(0)]],
    constant half* templates [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.cols || gid.y >= u.rows) return;
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);

    float2 wDir = float2(cos(u.windRad), -sin(u.windRad));
    float2 wPerp = float2(-wDir.y, wDir.x);

    float2 cellOrigin = float2(gid) * u.cell;
    float2 uv00 = cellOrigin * u.invRes;
    float2 uv10 = (cellOrigin + float2(u.cell.x, 0.0f)) * u.invRes;
    float2 uv01 = (cellOrigin + float2(0.0f, u.cell.y)) * u.invRes;
    float2 uv11 = (cellOrigin + u.cell) * u.invRes;

    BreezeEval b00 = evalBreeze(uv00, wDir, wPerp, u, tMaps, s, u.t);
    BreezeEval b10 = evalBreeze(uv10, wDir, wPerp, u, tMaps, s, u.t);
    BreezeEval b01 = evalBreeze(uv01, wDir, wPerp, u, tMaps, s, u.t);
    BreezeEval b11 = evalBreeze(uv11, wDir, wPerp, u, tMaps, s, u.t);

    CellLuma cell = {};
    float3 sum = float3(0.0f);
    float3 mxCol = float3(0.0f);
    for (int y = 0; y < 7; y++) {
        float fy = (float(y) + 0.5f) * (1.0f / 7.0f);
        float2 dispL = mix(b00.dispUv, b01.dispUv, fy);
        float2 dispR = mix(b10.dispUv, b11.dispUv, fy);
        for (int x = 0; x < 5; x++) {
            float fx = (float(x) + 0.5f) * (1.0f / 5.0f);
            float2 disp = mix(dispL, dispR, fx);
            float2 uv = (cellOrigin + (float2(float(x), float(y)) + 0.5f) * u.scale) * u.invRes;
            float2 sampleUv = clamp(uv - disp, 0.0f, 1.0f);
            float3 sampleColour = tImg.sample(s, sampleUv).rgb;
            float value = luma709(sampleColour);
            cell.samples[y * 5 + x] = value;
            cell.sum += value;
            cell.squared += value * value;
            float3 c = pow(max(sampleColour, 0.0f), float3(2.2f));
            sum += c;
            mxCol = max(mxCol, c);
        }
    }

    float crest = 0.25f * (b00.crestSheen + b10.crestSheen + b01.crestSheen + b11.crestSheen);
    float2 dispCenter = 0.25f * (b00.dispUv + b10.dispUv + b01.dispUv + b11.dispUv);
    float dTheta = 0.25f * (b00.dTheta + b10.dTheta + b01.dTheta + b11.dTheta);

    float3 lin = mix(sum * (1.0f / 35.0f), mxCol, 0.22f);
    lin *= mix(float3(0.89f, 0.93f, 0.97f), float3(1.20f, 1.15f, 1.02f), crest);

    float2 cellCenter = (cellOrigin + u.cell * 0.5f) * u.invRes;
    float4 centerMap = tMaps.sample(s, clamp(cellCenter - dispCenter, 0.0f, 1.0f));
    float2 v = centerMap.ba * 2.0f - 1.0f;
    float c2 = cos(2.0f * dTheta);
    float s2 = sin(2.0f * dTheta);
    float2 vr = float2(v.x * c2 - v.y * s2, v.x * s2 + v.y * c2);

    float coh = length(vr);
    float theta = coh > 1e-4f ? glMod(0.5f * atan2(vr.y, vr.x), PI) : 0.0f;
    float bin = glMod(floor(theta * (8.0f / PI) + 0.5f), 8.0f);
    float conf = clamp(coh, 0.0f, 1.0f);

    packAsciiCell(gid, lin, conf, theta, bin, cellCenter, u.sat, u.glyphBoost, u.highlightBoost,
                  matchGlyph(cell, templates), tPacked);
}

// ============================================================================
// 4c. Planar XOR-Delta GPU Frame Reconstruction Kernel (.lacache v2 / In-Memory)
// ============================================================================

struct PlanarApplyUniforms {
    uint cellCount;
    uint isDelta;
};

kernel void applyPlanarDeltaKernel(
    device const uchar* planarBuf [[buffer(0)]],
    device uint2* packedCells [[buffer(1)]],
    constant PlanarApplyUniforms& u [[buffer(2)]],
    uint gid [[thread_position_in_grid]]
) {
    uint base = gid * 4u;
    uint n = u.cellCount;
    if (base >= n) return;

    // 4-cell vectorized loop improves L1 cache line coalescence across all 8 planes
    uint count = min(4u, n - base);
    for (uint k = 0u; k < count; k++) {
        uint idx = base + k;
        uint p0 = uint(planarBuf[0u * n + idx]);
        uint p1 = uint(planarBuf[1u * n + idx]);
        uint p2 = uint(planarBuf[2u * n + idx]);
        uint p3 = uint(planarBuf[3u * n + idx]);
        uint p4 = uint(planarBuf[4u * n + idx]);
        uint p5 = uint(planarBuf[5u * n + idx]);
        uint p6 = uint(planarBuf[6u * n + idx]);
        uint p7 = uint(planarBuf[7u * n + idx]);
        uint2 val = uint2(
            p0 | (p1 << 8u) | (p2 << 16u) | (p3 << 24u),
            p4 | (p5 << 8u) | (p6 << 16u) | (p7 << 24u)
        );
        if (u.isDelta != 0u) {
            packedCells[idx] ^= val;
        } else {
            packedCells[idx] = val;
        }
    }
}

// ============================================================================
// 5. Steady-State Player Fullscreen Blit Shaders (3 vertices, 1 render pass)
// ============================================================================

struct BlitUniforms {
    float2 invCellDrawable;   // precomputed gridToDrawableInv * invCell
    uint cols;
    uint rows;
    float invPhysicalScale;   // for physical-pixel SDF AA
    uint atlasCellW;
    uint atlasCellH;
    uint atlasWidth;
    uint isExactAtlas;        // 1 when bitmap chars OR 1:1 drawable-to-atlas cell match
    uint frameCellOffset;     // uint2 cell index into packedCells (0 for staging buffer)
};

struct FullscreenOut {
    float4 position [[position]];
};

vertex FullscreenOut fullscreenVertex(uint vid [[vertex_id]]) {
    float2 pos = float2(vid == 1 ? 3.0f : -1.0f, vid == 2 ? 3.0f : -1.0f);
    FullscreenOut out;
    out.position = float4(pos, 0.0f, 1.0f);
    return out;
}

// Both effects store a mean and an ink colour. Center the coverage of the
// selected stroke to keep its block brightness stable when the glyph changes.
inline half4 packedTone(uint2 pair, half mask, constant float* covers) {
    uint code = pair.x >> 24u;
    half3 ink = unpack_unorm4x8_to_half(pair.x).rgb;
    half3 mean = unpack_unorm4x8_to_half(pair.y).rgb;
    half coverage = half(covers[min(code & glyphBits, glyphCount - 1u)]);
    half centered = (mask - coverage) / max(coverage, 1.0h - coverage);
    half luminance = dot(mean, half3(0.2126h, 0.7152h, 0.0722h));
    return half4(glyphTone(mean, ink, luminance, centered, code), 1.0h);
}

fragment half4 blitPixelFragment(
    FullscreenOut in [[stage_in]],
    constant BlitUniforms& u [[buffer(0)]],
    constant float* covers [[buffer(3)]],
    device const uint2* packedCells [[buffer(2)]],
    texture2d<half, access::read> tPixelAtlas [[texture(1)]]
) {
    float2 cellF = in.position.xy * u.invCellDrawable;
    int2 cell = clamp(int2(floor(cellF)), int2(0), int2(int(u.cols) - 1, int(u.rows) - 1));
    float2 frac = fract(cellF);

    uint2 pair = packedCells[u.frameCellOffset + uint(cell.y) * u.cols + uint(cell.x)];
    uint idx = min(41u, (pair.x >> 24u) & glyphBits);

    uint locX = min(4u, uint(frac.x * 5.0f));
    // Pixel atlas rows are bottom-up; Metal fragCoord Y is top-down
    uint locY = 6u - min(6u, uint(frac.y * 7.0f));
    half m = tPixelAtlas.read(uint2(idx * 5u + locX, locY)).r;
    if ((pair.x >> 24u) > glyphBits) return packedTone(pair, m, covers);
    half3 col = m > 0.5h
        ? unpack_unorm4x8_to_half(pair.x).rgb
        : unpack_unorm4x8_to_half(pair.y).rgb;
    return half4(col, 1.0h);
}

fragment half4 blitVectorFragment(
    FullscreenOut in [[stage_in]],
    constant BlitUniforms& u [[buffer(0)]],
    constant float* dotRadii [[buffer(1)]],
    constant float* covers [[buffer(3)]],
    device const uint2* packedCells [[buffer(2)]]
) {
    float2 cellF = in.position.xy * u.invCellDrawable;
    int2 cell = clamp(int2(floor(cellF)), int2(0), int2(int(u.cols) - 1, int(u.rows) - 1));
    half2 frac = half2(fract(cellF));

    uint2 pair = packedCells[u.frameCellOffset + uint(cell.y) * u.cols + uint(cell.x)];
    half4 inkIdx = unpack_unorm4x8_to_half(pair.x);
    half4 bgAng = unpack_unorm4x8_to_half(pair.y);
    uint idx = min(41u, (pair.x >> 24u) & glyphBits);

    // Convert top-down cell frac [0,1] to Y-up 5x7 local coords centered at (0,0) in FP16
    half2 q = half2((frac.x - 0.5h) * 5.0h, (0.5h - frac.y) * 7.0h);
    half aa = half(0.55f * u.invPhysicalScale);
    half alpha;
    if (idx >= 10u) {
        uint w = (idx - 10u) >> 3;
        half theta = bgAng.a * half(PI);
        half c;
        half s = sincos(theta, c);
        half2 dir = half2(c, s);
        half2 dim = STROKE_DIM_H[w];
        half along = clamp(dot(q, dir), -dim.x, dim.x);
        half dist = length(q - dir * along) - dim.y;
        alpha = smoothstep(aa, -aa, dist);
    } else {
        half r = half(dotRadii[idx]);
        alpha = r > 0.0h ? smoothstep(aa, -aa, length(q) - r) : 0.0h;
    }
    if ((pair.x >> 24u) > glyphBits) return packedTone(pair, alpha, covers);
    return half4(mix(bgAng.rgb, inkIdx.rgb, alpha), 1.0h);
}

// At native resolution every pixel center is at least half a pixel from a cell edge.
fragment half4 blitNativeCharsFragment(
    FullscreenOut in [[stage_in]],
    constant BlitUniforms& u [[buffer(0)]],
    constant float* covers [[buffer(3)]],
    device const uint2* packedCells [[buffer(2)]],
    texture2d<half, access::read> atlas [[texture(1)]]
) {
    uint2 pixel = uint2(in.position.xy);
    uint2 cell = uint2(in.position.xy * u.invCellDrawable);
    uint2 local = pixel - cell * uint2(u.atlasCellW, u.atlasCellH);
    uint2 pair = packedCells[u.frameCellOffset + cell.y * u.cols + cell.x];
    uint idx = textGlyph((pair.x >> 24u) & glyphBits, pair.y >> 24u);
    half mask = atlas.read(uint2(idx * u.atlasCellW + local.x, u.atlasCellH - 1u - local.y)).r;
    if ((pair.x >> 24u) > glyphBits) return packedTone(pair, mask, covers);
    float3 ink = unpack_unorm4x8_to_float(pair.x).rgb;
    float3 base = unpack_unorm4x8_to_float(pair.y).rgb;
    ensureTextContrast(ink, base);
    return half4(mix(half3(base), half3(ink), mask), 1.0h);
}

fragment half4 blitCharsFragment(
    FullscreenOut in [[stage_in]],
    constant BlitUniforms& u [[buffer(0)]],
    constant float* covers [[buffer(3)]],
    device const uint2* packedCells [[buffer(2)]],
    texture2d<half, access::sample> tCharsAtlas [[texture(1)]]
) {
    float2 cellF = in.position.xy * u.invCellDrawable;
    int2 cell = clamp(int2(floor(cellF)), int2(0), int2(int(u.cols) - 1, int(u.rows) - 1));
    float2 frac = fract(cellF);

    uint2 pair = packedCells[u.frameCellOffset + uint(cell.y) * u.cols + uint(cell.x)];
    uint idx = textGlyph((pair.x >> 24u) & glyphBits, pair.y >> 24u);

    half m;
    if (u.isExactAtlas != 0u) {
        uint locX = min(u.atlasCellW - 1u, uint(frac.x * float(u.atlasCellW)));
        uint locY = (u.atlasCellH - 1u) - min(u.atlasCellH - 1u, uint(frac.y * float(u.atlasCellH)));
        m = tCharsAtlas.read(uint2(idx * u.atlasCellW + locX, locY)).r;
    } else {
        constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float cw = float(u.atlasCellW);
        float ch = float(u.atlasCellH);
        // Clamp inside the glyph cell [0.5, cw-0.5] so adjacent atlas glyphs never bleed
        float gx = clamp(frac.x * cw, 0.5f, cw - 0.5f);
        float gy = clamp(frac.y * ch, 0.5f, ch - 0.5f);
        float uCoord = (float(idx) * cw + gx) / float(u.atlasWidth);
        // Chars atlas rows are bottom-up; Metal fragCoord Y is top-down
        float vCoord = (ch - gy) / ch;
        m = tCharsAtlas.sample(linSampler, float2(uCoord, vCoord)).r;
    }
    if ((pair.x >> 24u) > glyphBits) return packedTone(pair, m, covers);
    float3 ink = unpack_unorm4x8_to_float(pair.x).rgb;
    float3 base = unpack_unorm4x8_to_float(pair.y).rgb;
    ensureTextContrast(ink, base);
    return half4(mix(half3(base), half3(ink), m), 1.0h);
}


// Retain thin lines at half resolution. Smooth gradients and low-level noise stay in the cell colour.
constant float detailRange = 0.25f;
constant float motionRangePixels = 40.0f;

kernel void breezeDetailKernel(
    texture2d<float, access::sample> photo [[texture(0)]],
    texture2d<float, access::write> details [[texture(1)]],
    constant EffectReduceUniforms& settings [[buffer(1)]],
    uint2 pixel [[thread_position_in_grid]]
) {
    constexpr sampler area(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float2 uv = (float2(pixel) + 0.5f) * 2.0f * settings.invRes;
    float fineLuma = luma709(photo.sample(area, uv, level(1.0f)).rgb);
    float2 radius = 0.25f * settings.cell * settings.invRes;
    float lod = log2(settings.scale) + 1.5f;
    float surround = 0.0f;
    for (int y = -1; y <= 1; y += 2) {
        for (int x = -1; x <= 1; x += 2) {
            surround += luma709(photo.sample(area, uv + float2(x, y) * radius, level(lod)).rgb);
        }
    }
    float residual = fineLuma - surround * 0.25f;
    float strength = smoothstep(0.012f, 0.065f, abs(residual));
    float edge = strength * residual * (0.90f / (1.0f + 1.75f * abs(residual)));
    details.write(float4(edge / detailRange), pixel);
}

// One entry per cell and time sample. Store the desired mean separately from
// the ink so a change in character coverage cannot pump the cell brightness.
kernel void breezeColoursKernel(
    texture2d<float, access::sample> photo [[texture(0)]],
    texture2d<float, access::sample> structure [[texture(1)]],
    device uint* packedColours [[buffer(0)]],
    device char2* motion [[buffer(2)]],
    constant uint& motionRowBytes [[buffer(3)]],
    constant EffectReduceUniforms& settings [[buffer(1)]],
    uint3 sampleIndex [[thread_position_in_grid]],
    uint3 sampleCount [[threads_per_grid]]
) {
    constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler areaSampler(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
    float2 centre = (float2(sampleIndex.xy) + 0.5f) * settings.cell * settings.invRes;
    float2 wind = float2(cos(settings.windRad), -sin(settings.windRad));
    float phase = float(sampleIndex.z) / float(sampleCount.z);
    BreezeEval breeze = evalBreeze(centre, wind, float2(-wind.y, wind.x), settings, structure, linearSampler, phase);
    // One motion vector per 2x2 cells. Interpolating across the grid keeps diagonal lines connected.
    if (settings.scale > 1.0f && ((sampleIndex.x | sampleIndex.y) & 1u) == 0u) {
        float2 displacement = breeze.dispUv / (settings.invRes * motionRangePixels);
        uint row = sampleIndex.z * ((settings.rows + 1u) / 2u) + sampleIndex.y / 2u;
        motion[row * (motionRowBytes / 2u) + sampleIndex.x / 2u] =
            char2(rint(clamp(displacement, -1.0f, 1.0f) * 127.0f));
    }
    float2 source = centre - breeze.dispUv;

    float3 sum = 0.0f;
    float3 peak = 0.0f;
    float mipLevel = log2(settings.scale);
    for (int y = -3; y <= 3; y++) {
        for (int x = -2; x <= 2; x++) {
            float2 uv = source + float2(x, y) * settings.scale * settings.invRes;
            float3 colour = photo.sample(areaSampler, uv, level(mipLevel)).rgb;
            sum += colour;
            peak = max(peak, colour);
        }
    }
    // Restore local contrast once per block. Compress large differences to keep
    // strong contours from breaking into a mosaic of bright and dark cells.
    float3 average = sum / float(cellSamples);
    float3 wide = photo.sample(areaSampler, source, level(mipLevel + 3.3f)).rgb;
    float3 centreSignal = photo.sample(areaSampler, source, level(mipLevel + 1.45f)).rgb;
    float local = luma709(average - wide) + 0.45f * luma709(centreSignal - average);
    float gain = smoothstep(0.012f, 0.06f, abs(local));
    float3 colour = saturate(mix(average, peak, 0.045f) + local * gain * 0.38f / (1.0f + 6.0f * abs(local)));
    colour *= mix(float3(0.94f, 0.96f, 0.985f), float3(1.095f, 1.075f, 1.01f), breeze.crestSheen);
    colour = saturate(mix(float3(luma709(colour)), colour, 1.12f) * 1.035f);
    uint address = (sampleIndex.z * settings.rows + sampleIndex.y) * settings.cols + sampleIndex.x;
    uint3 rgb = uint3(rint(colour * 1023.0f));
    packedColours[address] = rgb.r | (rgb.g << 10u) | (rgb.b << 20u);
}

struct BreezeUnpackUniforms {
    float2 cellStepUv;
    float glyphBoost;
    float highlightBoost;
};

kernel void unpackBreezeCellsKernel(
    device const uint* packedColours [[buffer(0)]],
    device uint2* cells [[buffer(1)]],
    constant BreezeUnpackUniforms& settings [[buffer(2)]],
    constant uint2& offsets [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]
) {
    uint index = gid.y * grid.x + gid.x;
    uint packed = packedColours[offsets.x + index];
    float3 colour = float3(uint3(packed, packed >> 10u, packed >> 20u) & 1023u) / 1023.0f;
    float2 centre = (float2(gid) + 0.5f) * settings.cellStepUv;
    float3 ink, mean;
    cellColours(colour, centre, settings.glyphBoost, settings.highlightBoost, ink, mean);
    cells[offsets.y + index] = uint2(pack_float_to_unorm4x8(float4(ink, 0.0f)),
                                     pack_float_to_unorm4x8(float4(mean, 0.0f)));
}

// Resolve blank cells during baking so playback still reads a single glyph.
kernel void collectBreezeGlyphsKernel(
    texture2d<float, access::read> packed [[texture(0)]],
    device uchar* glyphs [[buffer(0)]],
    constant uint& frameOffset [[buffer(1)]],
    uint2 cell [[thread_position_in_grid]],
    uint2 grid [[threads_per_grid]]
) {
    uint index = uint(round(packed.read(uint2(cell.x * 2, cell.y)).a * 255.0f));
    glyphs[frameOffset + cell.y * grid.x + cell.x] =
        uchar(index >= densityStroke ? (index & glyphBits) : index);
}

struct BreezePlayback {
    float2 cellsPerPixel;
    uint currentOffset;
    uint nextOffset;
    uint glyphOffset;
    uint columns;
    uint cellWidth;
    float blend;
    float2 motionScale;
    float phase;
};

fragment half4 blitBreezeFragment(
    FullscreenOut in [[stage_in]],
    constant BreezePlayback& playback [[buffer(0)]],
    device const uint2* cells [[buffer(1)]],
    device const uchar* glyphs [[buffer(2)]],
    texture2d<half, access::read> atlas [[texture(0)]],
    texture2d<half, access::sample> details [[texture(1)]],
    texture3d<half, access::sample> motion [[texture(2)]]
) {
    float2 position = in.position.xy * playback.cellsPerPixel;
    uint2 cell = uint2(position);
    uint address = cell.y * playback.columns + cell.x;
    uint2 current = cells[address + playback.currentOffset];
    uint2 next = cells[address + playback.nextOffset];
    half blend = half(playback.blend);
    half3 ink = mix(unpack_unorm4x8_to_half(current.x).rgb, unpack_unorm4x8_to_half(next.x).rgb, blend);
    half3 mean = mix(unpack_unorm4x8_to_half(current.y).rgb, unpack_unorm4x8_to_half(next.y).rgb, blend);

    // Only colour interpolates. Every pixel of the cell uses the same single glyph.
    uint code = glyphs[playback.glyphOffset + address];
    uint glyph = code & glyphBits;
    uint2 dimensions = uint2(playback.cellWidth, atlas.get_height());
    uint2 local = uint2(fract(position) * float2(dimensions));
    local.y = dimensions.y - 1u - local.y;
    half mask = atlas.read(local + uint2(glyph * dimensions.x, 0)).r;
    half luminance = dot(mean, half3(0.2126h, 0.7152h, 0.0722h));
    half3 colour = glyphTone(mean, ink, luminance, mask, code);
    if (playback.cellWidth == 5u) return half4(colour, 1.0h);

    // The first stored vector is centred on cell zero. Wrap only the time axis at the loop seam.
    constexpr sampler windSampler(coord::normalized, filter::linear, s_address::clamp_to_edge,
                                  t_address::clamp_to_edge, r_address::repeat);
    float3 uv = float3((position + 0.5f) * playback.motionScale, playback.phase);
    float2 displacement = float2(motion.sample(windSampler, uv).xy) * motionRangePixels;
    float2 source = position * float2(dimensions) - displacement;
    constexpr sampler linearPixel(coord::pixel, address::clamp_to_edge, filter::linear);
    half detail = details.sample(linearPixel, source * 0.5f).r * half(detailRange);
    // Keep a faint contour between letters and concentrate detail on the strokes.
    half weight = smoothstep(0.0h, 0.76h, mask);
    detail = clamp(detail, -0.75h * luminance, max(0.0h, 0.95h - luminance));
    return half4(colour + detail * (0.27h + 0.86h * weight), 1.0h);
}
