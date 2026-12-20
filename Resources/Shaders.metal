// Veneer shader library (wallpaper engine).
// Every look is a stateless, single-pass fragment function "fx_<id>" that
// reads the wallpaper canvas (texture 0, already aspect-filled to the screen)
// and writes an opaque colour. gen_* looks are procedural and ignore texture 0.
// Pixel coordinates (in.pos.xy) are output pixels, origin top-left.

#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float2 resolution; // output size in pixels
    float  time;       // seconds since look start
    float  intensity;  // 0..1 user slider
    float  scale;      // backing scale (pixels per point)
    float  style;      // integer-valued style index
    float2 mouse;      // cursor in pixels, origin top-left
};

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

constexpr sampler sLin(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler sNear(coord::normalized, address::clamp_to_edge, filter::nearest);

vertex VOut vtx(uint vid [[vertex_id]]) {
    float2 t = float2(float((vid << 1) & 2), float(vid & 2));
    VOut o;
    o.pos = float4(t * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    o.uv = t;
    return o;
}

#define FX(name) fragment half4 fx_##name(VOut in [[stage_in]], \
    texture2d<half> src [[texture(0)]], constant Uniforms& u [[buffer(0)]])

// ---------------------------------------------------------------- helpers

static inline half3 tap(texture2d<half> t, float2 uv) { return t.sample(sLin, uv).rgb; }
static inline half3 tapN(texture2d<half> t, float2 uv) { return t.sample(sNear, uv).rgb; }
static inline half luma(half3 c) { return dot(c, half3(0.2126h, 0.7152h, 0.0722h)); }
static inline float2 texel(texture2d<half> t) { return 1.0 / float2(t.get_width(), t.get_height()); }
static inline half4 outc(half3 c) { return half4(clamp(c, 0.0h, 1.0h), 1.0h); }
static inline half3 sat3(half3 c, half s) { half l = luma(c); return mix(half3(l), c, s); }
static inline half k_(constant Uniforms& u) { return half(clamp(u.intensity, 0.0, 1.0)); }
// stylised looks: full effect from intensity 0.75 (the default) upward
static inline half kfull(constant Uniforms& u) { return half(clamp(u.intensity * 1.3334, 0.0, 1.0)); }
static inline int styleIx(constant Uniforms& u) { return int(u.style + 0.5); }

// integer hash -> [0,1)
static inline float hashu(uint2 q) {
    q *= uint2(1597334673u, 3812015801u);
    uint n = (q.x ^ q.y) * 1597334673u;
    n ^= n >> 16;
    n *= 2246822519u;
    return float(n) * 2.3283064365386963e-10;
}
static inline float hashu3(uint3 q) {
    q *= uint3(1597334673u, 3812015801u, 2798796415u);
    uint n = (q.x ^ q.y ^ q.z) * 1597334673u;
    n ^= n >> 16;
    n *= 2246822519u;
    return float(n) * 2.3283064365386963e-10;
}
// cheap all-float hash for lattice points (fine for |p| < ~1e4)
static inline float hashf(float2 p) {
    float3 p3 = fract(float3(p.xyx) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}
static inline float hashp(float2 p) { return hashf(floor(p)); }
static inline float hashpt(float2 p, float frame) {
    return hashu3(uint3(uint2(int2(floor(p)) + 65536), uint(frame)));
}

// smooth value noise
static inline float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hashf(i), b = hashf(i + float2(1, 0));
    float c = hashf(i + float2(0, 1)), d = hashf(i + float2(1, 1));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

// ordered dither thresholds in (0,1)
static inline half bayer8(float2 p) {
    uint2 q = uint2(int2(floor(p)) + 65536) & 7u;
    uint x = q.x, z = q.x ^ q.y;
    uint v = ((z & 1u) << 5) | ((x & 1u) << 4) | ((z & 2u) << 2) | ((x & 2u) << 1) | ((z & 4u) >> 1) | ((x & 4u) >> 2);
    return (half(v) + 0.5h) / 64.0h;
}
static inline half bayer4(float2 p) {
    uint2 q = uint2(int2(floor(p)) + 65536) & 3u;
    uint x = q.x, z = q.x ^ q.y;
    uint v = ((z & 1u) << 3) | ((x & 1u) << 2) | ((z & 2u)) | ((x & 2u) >> 1);
    return (half(v) + 0.5h) / 16.0h;
}
static inline half ign(float2 p) {
    return half(fract(52.9829189 * fract(dot(floor(p), float2(0.06711056, 0.00583715)))));
}

static inline half vignette(float2 uv, float amt) {
    float2 d = uv - 0.5;
    return half(clamp(1.0 - amt * dot(d, d) * 2.0, 0.0, 1.0));
}
static inline half aastep(float t, float m, float aa) { return half(1.0 - smoothstep(t - aa, t + aa, m)); }

// 4-tap diagonal gradient (cheap Sobel); returns (centre rgb, gradient magnitude)
static inline half4 edges(texture2d<half> src, float2 uv, float r) {
    float2 ts = texel(src) * r;
    half3 c = tap(src, uv);
    half a = luma(tap(src, uv + float2(-ts.x, -ts.y)));
    half b = luma(tap(src, uv + float2( ts.x, -ts.y)));
    half d = luma(tap(src, uv + float2(-ts.x,  ts.y)));
    half e = luma(tap(src, uv + float2( ts.x,  ts.y)));
    half gx = (b + e) - (a + d);
    half gy = (d + e) - (a + b);
    return half4(c, sqrt(gx * gx + gy * gy));
}

// uv of the centre of the cell (size in pixels) containing pixel p
static inline float2 cellUV(float2 p, float2 cell, float2 res) {
    return (floor(p / cell) + 0.5) * cell / res;
}

static inline float3 toLin(half3 c) { return pow(float3(c), 2.2); }
static inline half3 toGam(float3 c) { return half3(pow(max(c, 0.0), 1.0 / 2.2)); }

// ================================================================ RETRO

FX(crt) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float period = max(3.0, floor(3.0 * u.scale));
    float row = floor(p.y / period);
    float fy = fract(p.y / period) - 0.5;
    float2 uvl = float2(in.uv.x, (row + 0.5) * period / u.resolution.y);
    float2 ts = texel(src) * 2.5;
    half3 c0 = tap(src, in.uv);
    half3 c = tap(src, uvl);
    half3 bl = (tap(src, in.uv + float2(ts.x, ts.y)) + tap(src, in.uv + float2(-ts.x, ts.y)) +
                tap(src, in.uv + float2(ts.x, -ts.y)) + tap(src, in.uv + float2(-ts.x, -ts.y))) * 0.25h;
    half l = luma(c);
    // beam gets wider on bright lines
    half w = mix(9.0h, 4.0h, l);
    half beam = exp(-half(fy * fy) * w * 4.0h);
    uint col = uint(p.x) % 3u;
    half3 mask = half3(col == 0u ? 1.0h : 0.0h, col == 1u ? 1.0h : 0.0h, col == 2u ? 1.0h : 0.0h);
    mask = mix(half3(1.0h), mask, 0.4h);
    half3 fx = c * beam * mask * 1.75h + bl * bl * 0.35h;
    fx = sat3(fx, 1.1h) * vignette(in.uv, 0.6);
    return outc(mix(c0, fx, k));
}

FX(pvm) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float period = max(2.0, floor(2.0 * u.scale));
    float row = floor(p.y / period);
    float fy = fract(p.y / period) - 0.5;
    float2 uvl = float2(in.uv.x, (row + 0.5) * period / u.resolution.y);
    half3 c0 = tap(src, in.uv);
    half3 c = tap(src, uvl);
    half l = luma(c);
    half beam = exp(-half(fy * fy) * mix(14.0h, 6.0h, l));
    uint col = uint(p.x) % 3u;
    half3 mask = half3(col == 0u ? 1.0h : 0.0h, col == 1u ? 1.0h : 0.0h, col == 2u ? 1.0h : 0.0h);
    mask = mix(half3(1.0h), mask, 0.25h);
    half3 fx = sat3(c * c * 0.25h + c * 0.75h, 1.15h) * beam * mask * 1.35h;
    return outc(mix(c0, fx, k));
}

static inline half4 phosphor(VOut in, texture2d<half> src, constant Uniforms& u, half3 tint) {
    half k = kfull(u);
    float2 ts = texel(src) * 2.0;
    half3 c0 = tap(src, in.uv);
    half l = luma(c0);
    half g = (luma(tap(src, in.uv + float2(ts.x, ts.y))) + luma(tap(src, in.uv + float2(-ts.x, ts.y))) +
              luma(tap(src, in.uv + float2(ts.x, -ts.y))) + luma(tap(src, in.uv + float2(-ts.x, -ts.y)))) * 0.25h;
    l = smoothstep(0.03h, 0.97h, l);
    float lines = 0.88 + 0.12 * cos(6.2831853 * in.pos.y / max(2.0, floor(2.0 * u.scale)));
    half e = l * half(lines) + g * g * 0.3h;
    half3 fx = tint * e + half3(e * e * e) * 0.25h + tint * 0.035h;
    fx *= vignette(in.uv, 0.5);
    return outc(mix(c0, fx, k));
}

FX(green_phosphor) { return phosphor(in, src, u, half3(0.25h, 1.0h, 0.40h)); }
FX(amber)          { return phosphor(in, src, u, half3(1.0h, 0.62h, 0.12h)); }

FX(gameboy) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float cell = max(2.0, floor(3.0 * u.scale));
    float2 ci = floor(p / cell);
    half3 c = tap(src, (ci + 0.5) * cell / u.resolution);
    half l = luma(c);
    l = clamp((l - 0.5h) * 1.2h + 0.52h, 0.0h, 1.0h);
    half q = clamp(floor(l * 3.0h + bayer4(ci) * 0.9h + 0.05h), 0.0h, 3.0h);
    const half3 pal0 = half3(0.06h, 0.22h, 0.06h);
    const half3 pal1 = half3(0.19h, 0.38h, 0.19h);
    const half3 pal2 = half3(0.55h, 0.67h, 0.06h);
    const half3 pal3 = half3(0.61h, 0.74h, 0.06h);
    half3 fx = q < 0.5h ? pal0 : (q < 1.5h ? pal1 : (q < 2.5h ? pal2 : pal3));
    float2 f = p - ci * cell;
    half grid = (f.x < 1.0 || f.y < 1.0) ? 0.88h : 1.0h;
    fx *= grid;
    return outc(mix(c, fx, k));
}

FX(mac1bit) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float2 pt = floor(p / max(1.0, floor(u.scale)));
    half3 c = tap(src, in.uv);
    half l = luma(c);
    l = clamp((l - 0.5h) * 1.2h + 0.5h, 0.0h, 1.0h);
    half thr = styleIx(u) == 1 ? ign(pt) : bayer8(pt);
    half b = l > thr ? 1.0h : 0.0h;
    half3 fx = mix(half3(0.0h), half3(1.0h), b);
    return outc(mix(c, fx, k));
}

FX(cga) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float cell = max(1.0, floor(2.0 * u.scale));
    float2 ci = floor(p / cell);
    half3 c = tap(src, (ci + 0.5) * cell / u.resolution);
    half3 d = c + (bayer4(ci) - 0.5h) * 0.5h;
    const half3 P0 = half3(0.0h), P1 = half3(0.33h, 1.0h, 1.0h), P2 = half3(1.0h, 0.33h, 1.0h), P3 = half3(1.0h);
    half d0 = distance_squared(d, P0), d1 = distance_squared(d, P1);
    half d2 = distance_squared(d, P2), d3 = distance_squared(d, P3);
    half3 fx = P0; half best = d0;
    if (d1 < best) { best = d1; fx = P1; }
    if (d2 < best) { best = d2; fx = P2; }
    if (d3 < best) { fx = P3; }
    return outc(mix(c, fx, k));
}

FX(pixelate) {
    float2 p = in.pos.xy;
    half k = k_(u);
    float pts = 2.0 + 12.0 * float(k * k);
    float cell = max(1.0, floor(pts * u.scale + 0.5));
    float2 ci = floor(p / cell);
    float2 cuv = (ci + 0.5) * cell / u.resolution;
    float2 o = 0.25 * cell / u.resolution;
    half3 c = (tap(src, cuv + float2(-o.x, -o.y)) + tap(src, cuv + float2(o.x, -o.y)) +
               tap(src, cuv + float2(-o.x, o.y)) + tap(src, cuv + float2(o.x, o.y))) * 0.25h;
    return outc(c);
}

FX(sixteen_bit) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float cell = max(1.0, floor(2.0 * u.scale));
    float2 ci = floor(p / cell);
    half3 c = tap(src, (ci + 0.5) * cell / u.resolution);
    half3 s = sat3(c, 1.15h);
    half b = bayer4(ci) - 0.5h;
    const half3 lv = half3(7.0h, 7.0h, 3.0h);           // 3-3-2 bit palette
    half3 fx = floor(clamp(s, 0.0h, 1.0h) * lv + 0.5h + b * 0.9h) / lv;
    return outc(mix(c, fx, k));
}

FX(vhs) {
    float2 p = in.pos.xy;
    half k = k_(u);
    float t = u.time;
    float frame = floor(t * 30.0);
    float line = floor(p.y / max(1.0, floor(2.0 * u.scale)));
    float y = in.uv.y;
    // tracking band rolling slowly down the screen
    float bp = fract(t * 0.045) * 1.3 - 0.15;
    float band = smoothstep(0.06, 0.0, abs(y - bp));
    float jit = (hashu3(uint3(uint(line), uint(frame), 7u)) - 0.5) * 0.0012
              + sin(y * 37.0 + t * 2.3) * 0.0006
              + band * (hashu3(uint3(uint(line), uint(frame), 3u)) - 0.3) * 0.012;
    float2 uv2 = in.uv + float2(jit * float(k), 0.0);
    float2 ts = texel(src);
    half3 c0 = tap(src, in.uv);
    half Y = luma(tap(src, uv2));
    half3 cs = (tap(src, uv2 + float2(2.0 * ts.x, 0)) + tap(src, uv2 + float2(5.0 * ts.x, 0)) +
                tap(src, uv2 + float2(9.0 * ts.x, 0))) * (1.0h / 3.0h);
    half3 fx = half3(Y) + (cs - luma(cs)) * 1.15h;
    fx = fx * 0.9h + 0.05h;                       // lifted blacks, soft whites
    fx *= half3(1.0h, 0.97h, 1.02h);
    float n = hashpt(p / max(1.0, floor(u.scale)), frame);
    fx += half((n - 0.5) * 0.09);
    fx += half(step(0.985 - 0.05 * band, n) * band) * 0.6h;
    return outc(mix(c0, fx, k));
}

FX(composite) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float2 ts = texel(src);
    half3 c = tap(src, in.uv);
    half3 a = tap(src, in.uv - float2(1.5 * ts.x, 0));
    half3 b = tap(src, in.uv + float2(1.5 * ts.x, 0));
    half3 d = tap(src, in.uv - float2(4.0 * ts.x, 0));
    half3 e = tap(src, in.uv + float2(4.0 * ts.x, 0));
    // luma with slight ringing, chroma low-passed
    half Y = luma(c) * 1.3h - (luma(a) + luma(b)) * 0.15h;
    half3 cw = (c + a + b + d + e) * 0.2h;
    half3 ch = cw - luma(cw);
    float2 pt = floor(p / max(1.0, floor(u.scale)));
    half crawl = half(sin(pt.x * 1.5707963 + pt.y * 3.1415926));
    half cm = length(ch);
    half3 fx = half3(Y) + ch * 1.1h + crawl * cm * 0.18h;
    fx *= half(0.93 + 0.07 * cos(6.2831853 * p.y / max(2.0, floor(2.0 * u.scale))));
    return outc(mix(c, fx, k));
}

FX(led_wall) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float cell = max(3.0, floor(6.0 * u.scale));
    float2 ci = floor(p / cell);
    half3 c = tap(src, (ci + 0.5) * cell / u.resolution);
    float2 f = (p - ci * cell) / cell - 0.5;
    float r = length(f);
    half dotm = aastep(0.36, r, 1.2 / cell);
    half halo = half(exp(-r * r * 18.0));
    half3 led = sat3(c, 1.3h);
    half3 fx = led * (dotm * 1.25h + halo * 0.25h) + half3(0.02h);
    return outc(mix(tap(src, in.uv), fx, k));
}

// ================================================================ PRINT & ART

static inline half4 cmykOf(half3 c) {
    half K = 1.0h - max(c.r, max(c.g, c.b));
    half inv = 1.0h / max(1.0h - K, 0.001h);
    half3 cmy = (1.0h - c - K) * inv;
    return half4(cmy, K);
}

static inline half dotCover(float2 f, float a, int st, float aa) {
    a = clamp(a, 0.0, 1.0);
    if (st == 1) return aastep(a * 0.5, abs(f.y), aa);                       // line
    if (st == 2) return aastep(sqrt(a) * 0.5, max(abs(f.x), abs(f.y)), aa);  // square
    if (st == 3) {                                                            // diamond
        float t = a <= 0.5 ? sqrt(a * 0.5) : 1.0 - sqrt((1.0 - a) * 0.5);
        return aastep(t, abs(f.x) + abs(f.y), aa);
    }
    return aastep(sqrt(a) * 0.7071, length(f), aa);                           // round
}

FX(halftone) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    int st = styleIx(u);
    float cell = 4.5 * u.scale;
    float aa = 0.8 / cell;
    half3 c0 = tap(src, in.uv);
    const float2 cs4[4] = {float2(0.9659258, 0.2588190), float2(0.2588190, 0.9659258), float2(1.0, 0.0), float2(0.7071068, 0.7071068)};
    half4 ink;
    for (int i = 0; i < 4; i++) {
        float s = cs4[i].y, co = cs4[i].x;
        float2x2 R = float2x2(float2(co, s), float2(-s, co));
        float2 q = (R * p) / cell;
        float2 ci = floor(q) + 0.5;
        float2 f = q - ci;
        float2 cp = transpose(R) * (ci * cell);
        half4 cm = cmykOf(tap(src, cp / u.resolution));
        ink[i] = dotCover(f, float(cm[i]), st, aa);
    }
    half3 paper = half3(0.98h, 0.97h, 0.94h);
    half3 r = paper;
    r *= mix(half3(1.0h), half3(0.0h, 0.64h, 0.92h), ink.x);
    r *= mix(half3(1.0h), half3(0.93h, 0.10h, 0.55h), ink.y);
    r *= mix(half3(1.0h), half3(1.0h, 0.92h, 0.05h), ink.z);
    r *= mix(half3(1.0h), half3(0.12h, 0.12h, 0.14h), ink.w);
    return outc(mix(c0, r, k));
}

FX(riso) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float2 off = float2(1.6, 1.1) * u.scale / u.resolution;
    half3 c0 = tap(src, in.uv);
    half3 a = tap(src, in.uv + off);
    half3 b = tap(src, in.uv - off);
    half dPink = clamp(1.0h - a.g * 1.05h, 0.0h, 1.0h);
    half dBlue = clamp(1.0h - b.r * 1.05h, 0.0h, 1.0h);
    float2 pt = p / max(1.0, u.scale);
    half vn = half(vnoise(p / (u.scale * 2.0)));
    half hh = half(hashp(pt));
    half n1 = hh * 0.5h + vn * 0.5h;
    half n2 = fract(hh * 37.719h) * 0.5h + (1.0h - vn) * 0.5h;
    dPink = smoothstep(0.3h, 0.7h, dPink * 1.1h + (n1 - 0.5h) * 0.45h);
    dBlue = smoothstep(0.3h, 0.7h, dBlue * 1.1h + (n2 - 0.5h) * 0.45h);
    half3 paper = half3(0.97h, 0.95h, 0.90h);
    half3 r = paper * mix(half3(1.0h), half3(1.0h, 0.30h, 0.56h), dPink)
                    * mix(half3(1.0h), half3(0.05h, 0.42h, 0.78h), dBlue);
    return outc(mix(c0, r, k));
}

FX(newspaper) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    float cell = 3.2 * u.scale;
    const float s = 0.7071068;
    float2x2 R = float2x2(float2(s, s), float2(-s, s));
    float2 q = (R * p) / cell;
    float2 ci = floor(q) + 0.5;
    float2 f = q - ci;
    half3 cc = tap(src, (transpose(R) * (ci * cell)) / u.resolution);
    half3 c0 = tap(src, in.uv);
    half lc = luma(cc), l0 = luma(c0);
    float a = float(1.0h - lc);
    half ink = aastep(sqrt(a) * 0.7071, length(f), 0.8 / cell);
    // local detail keeps text legible: darker-than-cell pixels add ink, lighter remove it
    ink = clamp(ink + (lc - l0) * 2.5h, 0.0h, 1.0h);
    half paperN = half(vnoise(p / (u.scale * 1.5)) * 0.04 + hashp(p) * 0.02);
    half3 paper = half3(0.92h, 0.90h, 0.84h) - paperN;
    half3 r = mix(paper, half3(0.12h, 0.12h, 0.13h), ink);
    return outc(mix(c0, r, k));
}

constant half3 DUO[8] = {
    half3(0.10h, 0.12h, 0.42h), half3(1.00h, 0.58h, 0.70h),   // Blue / Pink
    half3(0.22h, 0.05h, 0.32h), half3(1.00h, 0.84h, 0.38h),   // Purple / Gold
    half3(0.04h, 0.20h, 0.16h), half3(0.84h, 1.00h, 0.82h),   // Forest / Mint
    half3(0.07h, 0.10h, 0.26h), half3(0.98h, 0.36h, 0.28h),   // Navy / Coral
};

FX(duotone) {
    half k = kfull(u);
    int st = clamp(styleIx(u), 0, 3);
    half3 c = tap(src, in.uv);
    half l = smoothstep(0.02h, 0.98h, luma(c));
    half3 fx = mix(DUO[st * 2], DUO[st * 2 + 1], l);
    return outc(mix(c, fx, k));
}

FX(pencil) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    half4 e = edges(src, in.uv, 1.0);
    half l = luma(e.rgb);
    half stroke = clamp(e.a * 2.2h - 0.06h, 0.0h, 1.0h);
    float2 pp = p / u.scale;
    float wob = vnoise(pp * 0.08) * 3.0;
    half h1 = half(abs(fract((pp.x + pp.y + wob) * 0.25) - 0.5) * 2.0);
    half h2 = half(abs(fract((pp.x - pp.y + wob) * 0.22) - 0.5) * 2.0);
    half tone = 1.0h - l;
    half hatch = (1.0h - smoothstep(0.0h, 0.55h, h1)) * smoothstep(0.25h, 0.6h, tone)
               + (1.0h - smoothstep(0.0h, 0.55h, h2)) * smoothstep(0.55h, 0.85h, tone);
    half grain = half(hashp(p / max(1.0, floor(u.scale))));
    half dark = clamp(stroke * 0.9h + hatch * 0.35h * (0.6h + grain * 0.6h) + tone * tone * 0.35h, 0.0h, 1.0h);
    half3 paper = half3(0.97h, 0.96h, 0.93h) - grain * 0.03h;
    half3 r = mix(paper, half3(0.17h, 0.18h, 0.21h), dark);
    return outc(mix(e.rgb, r, k));
}

FX(blueprint) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    half4 e = edges(src, in.uv, 1.0);
    half l = luma(e.rgb);
    half lines = clamp(e.a * 6.0h - 0.04h, 0.0h, 1.0h);
    float2 g = fmod(p / u.scale, 16.0);
    float2 G = fmod(p / u.scale, 80.0);
    half grid = (g.x < 1.0 || g.y < 1.0) ? 0.10h : 0.0h;
    grid = (G.x < 1.0 || G.y < 1.0) ? 0.22h : grid;
    half tone = floor(l * 5.0h + 0.5h) / 5.0h;                 // posterised fill
    half3 bg = mix(half3(0.04h, 0.18h, 0.42h), half3(0.20h, 0.42h, 0.70h), tone)
             + half(vnoise(p / (u.scale * 40.0))) * 0.04h;
    half3 r = mix(bg, half3(0.90h, 0.95h, 1.0h), max(lines, grid));
    return outc(mix(e.rgb, r, k));
}

// 5x7 glyphs, rows top->bottom, bit 4 = leftmost. Ordered by ink coverage.
constant uchar GLYPH[10][7] = {
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00}, // ' '
    {0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C}, // .
    {0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00}, // -
    {0x00, 0x0C, 0x0C, 0x00, 0x0C, 0x0C, 0x00}, // :
    {0x00, 0x04, 0x04, 0x1F, 0x04, 0x04, 0x00}, // +
    {0x00, 0x00, 0x1F, 0x00, 0x1F, 0x00, 0x00}, // =
    {0x18, 0x19, 0x02, 0x04, 0x08, 0x13, 0x03}, // %
    {0x00, 0x15, 0x0E, 0x1F, 0x0E, 0x15, 0x00}, // *
    {0x0A, 0x0A, 0x1F, 0x0A, 0x1F, 0x0A, 0x0A}, // #
    {0x0E, 0x11, 0x17, 0x15, 0x17, 0x10, 0x0F}, // @
};

FX(ascii) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    int st = styleIx(u);
    float gp = max(1.0, floor(u.scale));
    float2 cell = float2(6.0, 8.0) * gp;
    float2 ci = floor(p / cell);
    half3 c = tap(src, (ci + 0.5) * cell / u.resolution);
    half l = luma(c);
    half v = st == 1 ? 1.0h - l : l;
    v = clamp((v - 0.5h) * 1.15h + 0.5h, 0.0h, 1.0h);
    int idx = clamp(int(v * 9.99h), 0, 9);
    int2 g = int2(floor((p - ci * cell) / gp));
    uint bit = 0u;
    if (g.x < 5 && g.y < 7) bit = (uint(GLYPH[idx][g.y]) >> uint(4 - g.x)) & 1u;
    half on = half(bit);
    half3 fx;
    if (st == 1)      fx = mix(half3(0.96h, 0.94h, 0.88h), half3(0.10h, 0.10h, 0.12h), on);
    else if (st == 2) fx = on * sat3(c, 1.3h) * 1.25h + (1.0h - on) * c * 0.06h;
    else              fx = on * half3(0.30h, 1.0h, 0.45h) * (0.55h + 0.45h * l) + half3(0.0h, 0.03h, 0.01h);
    return outc(mix(tap(src, in.uv), fx, k));
}

FX(ink_sketch) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    half4 e = edges(src, in.uv, 1.0);
    half lines = smoothstep(0.12h, 0.35h, e.a);
    half3 wash = floor(e.rgb * 4.0h + 0.5h) * 0.25h;
    wash = mix(sat3(mix(wash, e.rgb, 0.4h), 0.85h), half3(1.0h), 0.18h);
    half3 paper = half3(0.98h, 0.96h, 0.91h) - half(vnoise(p / (u.scale * 3.0))) * 0.05h;
    half3 r = paper * wash * (1.0h - lines * 0.88h);
    return outc(mix(e.rgb, r, k));
}

// ================================================================ FILM & PHOTO

FX(film_grain) {
    float2 p = in.pos.xy;
    half k = k_(u);
    half3 c = tap(src, in.uv);
    half l = luma(c);
    float g = (vnoise(p / (0.7 * u.scale)) - 0.5) * 1.4 + (hashp(p) - 0.5) * 0.6;
    half amp = 0.13h * k * (1.0h - abs(l * 2.0h - 1.0h) * 0.65h);
    half3 fx = c + half(g) * amp;
    fx = mix(fx, fx * fx * (3.0h - 2.0h * fx), 0.25h * k);     // gentle film curve
    fx = fx * (0.96h + 0.04h * (1.0h - k)) + 0.025h * k;       // slightly lifted blacks
    fx *= mix(1.0h, vignette(in.uv, 0.35), k);
    return outc(fx);
}

FX(sepia) {
    half k = k_(u);
    half3 c = tap(src, in.uv);
    half3 s = half3(dot(c, half3(0.393h, 0.769h, 0.189h)),
                    dot(c, half3(0.349h, 0.686h, 0.168h)),
                    dot(c, half3(0.272h, 0.534h, 0.131h)));
    s = s * 0.92h + half3(0.04h, 0.03h, 0.02h);
    s *= vignette(in.uv, 0.3);
    return outc(mix(c, s, k));
}

FX(cinematic) {
    half k = k_(u);
    half3 c = tap(src, in.uv);
    half l = luma(c);
    half3 s = mix(c, c * c * (3.0h - 2.0h * c), 0.5h);
    s += half3(-0.05h, 0.02h, 0.06h) * (1.0h - l) * (1.0h - l) * 1.4h;
    s += half3(0.09h, 0.03h, -0.07h) * l * l;
    s = sat3(s, 1.12h);
    return outc(mix(c, s, k));
}

FX(polaroid) {
    half k = k_(u);
    half3 c = tap(src, in.uv);
    half l = luma(c);
    half3 s = c * 0.84h + 0.09h;
    s += half3(0.05h, 0.02h, -0.05h) * l;
    s += half3(-0.02h, 0.01h, 0.04h) * (1.0h - l);
    s = sat3(s, 0.82h);
    s *= vignette(in.uv, 0.4);
    return outc(mix(c, s, k));
}

FX(cyanotype) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    half3 c = tap(src, in.uv);
    half l = smoothstep(0.0h, 1.0h, luma(c));
    half3 dark = half3(0.02h, 0.16h, 0.38h);
    half3 light = half3(0.88h, 0.93h, 0.96h);
    half3 s = mix(dark, light, pow(l, 0.85h));
    s -= half(vnoise(p / (u.scale * 2.5)) * 0.05 - 0.02);
    return outc(mix(c, s, k));
}

// Orton-style glow: 9 taps (centre + inner diamond + outer square, bilinear-filtered)
static inline half3 glowOf(texture2d<half> src, float2 uv, float2 r, half3 c, half amt) {
    float2 h = r * 0.5;
    half3 b = c
        + tap(src, uv + float2(h.x, 0)) + tap(src, uv - float2(h.x, 0))
        + tap(src, uv + float2(0, h.y)) + tap(src, uv - float2(0, h.y))
        + tap(src, uv + r * 0.7071) + tap(src, uv - r * 0.7071)
        + tap(src, uv + float2(r.x, -r.y) * 0.7071) + tap(src, uv + float2(-r.x, r.y) * 0.7071);
    b *= (1.0h / 9.0h);
    half3 glow = b * b * 1.1h;
    half3 scr = 1.0h - (1.0h - c) * (1.0h - glow);
    half3 fx = sat3(mix(scr, b, 0.25h), 1.1h) * 1.03h;
    return mix(c, fx, amt);
}

FX(dreamy_glow) {
    half3 c = tap(src, in.uv);
    return outc(glowOf(src, in.uv, float2(7.0 * u.scale) / u.resolution, c, k_(u)));
}

constant half3 IRON[6] = {
    half3(0.00h, 0.00h, 0.10h), half3(0.30h, 0.00h, 0.55h), half3(0.78h, 0.05h, 0.45h),
    half3(1.00h, 0.40h, 0.00h), half3(1.00h, 0.80h, 0.10h), half3(1.00h, 1.00h, 0.88h),
};

FX(thermal) {
    half k = kfull(u);
    half3 c = tap(src, in.uv);
    half t = clamp(luma(c) * 0.9h + (c.r - c.b) * 0.1h + 0.03h, 0.0h, 1.0h) * 4.999h;
    int i = int(t);
    half3 fx = mix(IRON[i], IRON[min(i + 1, 5)], fract(t));
    return outc(mix(c, fx, k));
}

FX(night_vision) {
    float2 p = in.pos.xy;
    half k = kfull(u);
    half3 c = tap(src, in.uv);
    half l = luma(c);
    l = pow(clamp(l * 1.5h + 0.04h, 0.0h, 1.0h), 0.85h);
    half n = half(hashp(p / max(1.0, floor(u.scale))) - 0.5) * 0.16h;
    half lines = half(0.92 + 0.08 * cos(6.2831853 * p.y / max(2.0, floor(2.0 * u.scale))));
    half3 fx = half3(0.18h, 1.0h, 0.30h) * (l + n) * lines + half3(l * l * 0.25h);
    float2 d = (p - u.resolution * 0.5) / u.resolution.y;
    fx *= half(1.0 - smoothstep(0.45, 0.95, length(d)));
    return outc(mix(c, fx, k));
}

FX(anaglyph) {
    half k = k_(u);
    float2 off = float2(3.0 * u.scale * float(k) / u.resolution.x, 0.0);
    half3 L = tap(src, in.uv - off);
    half3 R = tap(src, in.uv + off);
    return outc(half3(L.r * 0.85h + L.g * 0.15h * k, R.g, R.b));
}

FX(rgb_split) {
    half k = k_(u);
    float2 d = in.uv - 0.5;
    float2 off = (d * (0.006 + 0.03 * length(d)) + float2(1.2 * u.scale / u.resolution.x, 0.0)) * float(k);
    half r = tap(src, in.uv + off).r;
    half3 c = tap(src, in.uv);
    half b = tap(src, in.uv - off).b;
    return outc(half3(r, c.g, b));
}

FX(toy_camera) {
    half k = k_(u);
    float2 d = in.uv - 0.5;
    float r2 = dot(d, d);
    float2 off = d * r2 * 0.05 * float(k);
    half3 c0 = tap(src, in.uv);
    half3 c = (c0 * 2.0h + tap(src, in.uv + off) + tap(src, in.uv - off)) * 0.25h;
    half3 s = half3(smoothstep(0.04h, 0.92h, c.r), smoothstep(0.0h, 1.0h, c.g) * 1.04h, c.b * 0.78h + 0.1h);
    s = sat3(s, 1.3h);
    s *= half(clamp(1.0 - r2 * 2.6, 0.0, 1.0));
    float leak = exp(-length((in.uv - float2(1.05, 0.05)) * float2(1.6, 1.0)) * 3.5);
    s += half3(1.0h, 0.45h, 0.15h) * half(leak) * 0.45h;
    return outc(mix(c0, s, k));
}

// ================================================================ FUN

FX(glitch) {
    float2 p = in.pos.xy;
    half k = k_(u);
    float t = u.time;
    float frame = floor(t * 12.0);
    float slot = floor(t * 2.5);
    float burst = step(1.0 - 0.55 * float(k), hashu(uint2(uint(slot), 91u)));
    float bandH = (6.0 + 50.0 * hashu(uint2(uint(frame), 5u))) * u.scale;
    float band = floor(p.y / bandH);
    float rb = hashu3(uint3(uint(band), uint(frame), 11u));
    float shift = step(0.72, rb) * (rb - 0.86) * 0.18 * burst;
    float2 uv2 = in.uv + float2(shift, 0.0);
    float split = (0.0015 + 0.012 * burst * rb) * float(k);
    half r = tap(src, uv2 + float2(split, 0)).r;
    half3 c = tap(src, uv2);
    half b = tap(src, uv2 - float2(split, 0)).b;
    half3 fx = half3(r, c.g, b);
    float2 blk = floor(p / (float2(40.0, 14.0) * u.scale));
    float bh = hashu3(uint3(uint2(int2(blk) + 4096), uint(frame)));
    if (burst > 0.5 && bh > 0.94) fx = bh > 0.97 ? fx.gbr : 1.0h - fx;
    float sl = hashu(uint2(uint(floor(p.y / u.scale)), uint(frame)));
    fx += half(step(0.997, sl) * burst) * 0.5h;
    return outc(fx);
}

FX(tv_static) {
    float2 p = in.pos.xy;
    half k = k_(u);
    float t = u.time;
    float frame = floor(t * 30.0);
    half3 c = tap(src, in.uv);
    half n = half(hashpt(p / max(1.0, floor(u.scale)), frame));
    half roll = half(0.82 + 0.18 * sin((in.uv.y + t * 0.35) * 12.566));
    half3 st = half3(n * roll);
    half ghost = luma(c);
    half3 fx = mix(st, half3(ghost), 0.25h);
    return outc(mix(c, fx, k));
}

// ================================================================ ORIGINAL

FX(none) { return outc(tap(src, in.uv)); }

// ================================================================ LIVE PHOTO LOOKS (animated, use src)

// Rain on a fogged window: static beads that slowly evaporate + drops sliding down with clear trails.
FX(rain_glass) {
    half k = k_(u);
    float t = u.time;
    float asp = u.resolution.x / u.resolution.y;
    float2 q = in.uv * float2(asp, 1.0);
    float2 ofs = float2(0.0);
    float clear = 0.0;
    float spec = 0.0;

    // beads
    {
        const float cs = 0.05;
        float2 g = q / cs;
        float2 id = floor(g);
        float2 f = fract(g) - 0.5;
        float h1 = hashf(id), h2 = fract(h1 * 37.719), h3 = fract(h1 * 91.173);
        float2 c = (float2(h1, h2) - 0.5) * 0.5;
        float life = fract(t * 0.03 + h3 * 7.0);
        float r = (0.14 + 0.24 * h2) * smoothstep(0.0, 0.04, life) * (1.0 - life * 0.7);
        float ex = step(0.3, fract(h1 * 13.7));
        float2 dv = (f - c) / max(r, 1e-3);
        float d = length(dv);
        float m = (1.0 - smoothstep(0.75, 1.0, d)) * ex;
        ofs -= dv * (r * cs * 0.9) * m;
        clear = max(clear, m);
        spec += m * smoothstep(0.5, 0.0, length(dv - float2(-0.35, -0.4))) ;
    }
    // sliding drops
    {
        const float cw = 0.08;
        float gx = q.x / cw;
        float col = floor(gx);
        uint cid = uint(int(col) + 4096);
        float h = hashu(uint2(cid, 3u)), h2 = fract(h * 53.137);
        float speed = 0.018 + 0.03 * h;
        float y = fract(t * speed + h * 10.0) * 1.4 - 0.2;
        float wob = 0.18 * sin(q.y * 9.0 + h * 40.0) + 0.08 * sin(q.y * 23.0 + h2 * 20.0);
        float dx = (fract(gx) - 0.5 - wob * 0.5) * cw;
        float dy = q.y - y;
        float rad = 0.009 + 0.008 * h2;
        float2 dv = float2(dx, dy * (dy < 0.0 ? 0.75 : 1.3)) / rad;
        float d = length(dv);
        float act = step(0.35, h2);
        float m = (1.0 - smoothstep(0.7, 1.0, d)) * act;
        float trail = (1.0 - smoothstep(rad * 0.25, rad * 0.75, abs(dx))) * step(dy, 0.0)
                    * (1.0 - smoothstep(0.0, 0.3, -dy)) * act;
        ofs -= dv * rad * 0.9 * m;
        clear = max(clear, max(m, trail));
        spec += m * smoothstep(0.5, 0.0, length(dv - float2(-0.3, -0.45)));
    }

    float2 r = float2(3.0 * u.scale) / u.resolution;
    half3 fog = (tap(src, in.uv + float2(r.x, r.y)) + tap(src, in.uv + float2(-r.x, r.y))
               + tap(src, in.uv + float2(r.x, -r.y)) + tap(src, in.uv + float2(-r.x, -r.y))) * 0.25h;
    fog = sat3(fog, 0.85h) * 0.9h + half3(0.07h, 0.08h, 0.09h);
    half3 sharp = tap(src, in.uv + ofs * float2(1.0 / asp, 1.0));
    fog = mix(sharp, fog, k);                       // intensity = how fogged the glass is
    half3 fx = mix(fog, sharp * 1.04h, half(clear)) + half(min(spec, 1.0)) * 0.35h;
    return outc(fx);
}

// Gentle snowfall in three depth layers.
FX(snow) {
    half k = k_(u);
    float t = u.time;
    float pxu = u.resolution.y / 900.0;          // resolution-independent units
    float2 pp = in.pos.xy / pxu;
    half3 c = tap(src, in.uv);
    half3 base = mix(c, c * half3(0.90h, 0.96h, 1.04h) + 0.03h, k * 0.8h);
    float flakes = 0.0;
    for (int L = 0; L < 3; L++) {
        float fl = float(L);
        float cell = 90.0 - fl * 25.0;
        float speed = 26.0 - fl * 7.0;
        float size = 3.4 - fl * 0.9;
        float2 g = (pp + float2(t * 4.0 * (1.0 + fl), -t * speed)) / cell;
        float2 id = floor(g);
        float2 f = fract(g);
        float h1 = hashf(id + fl * 131.0);
        if (h1 < 0.35) continue;
        float h2 = fract(h1 * 37.719), h3 = fract(h1 * 91.173);
        float2 cpos = float2(0.5 + 0.28 * sin(t * (0.4 + 0.5 * h2) + h1 * 6.283), 0.2 + 0.6 * h3);
        float d = length((f - cpos) * cell);
        float a = 1.0 - smoothstep(size * 0.35, size, d);
        flakes += a * (0.95 - fl * 0.2);
    }
    half3 fx = base + half(min(flakes, 1.0)) * (half3(1.0h) - base) * 0.92h;
    return outc(mix(c, fx, k));
}

// Warm light leaks drifting slowly around the frame edges.
FX(light_leak) {
    half k = k_(u);
    float t = u.time;
    float asp = u.resolution.x / u.resolution.y;
    float2 q = in.uv * float2(asp, 1.0);
    half3 c = tap(src, in.uv);
    float2 c1 = float2(asp * (1.02 + 0.05 * sin(t * 0.05)), 0.25 + 0.3 * sin(t * 0.031));
    float2 c2 = float2(-0.05 + 0.05 * sin(t * 0.043), 0.7 + 0.25 * sin(t * 0.037 + 1.0));
    float2 c3 = float2(asp * (0.5 + 0.4 * sin(t * 0.023 + 2.0)), -0.1);
    float3 leak = float3(1.0, 0.42, 0.12) * exp(-distance_squared(q, c1) * 3.0) * (0.75 + 0.25 * sin(t * 0.11))
                + float3(1.0, 0.22, 0.32) * exp(-distance_squared(q, c2) * 4.0) * (0.65 + 0.35 * sin(t * 0.07 + 2.0))
                + float3(1.0, 0.75, 0.35) * exp(-distance_squared(q, c3) * 5.0) * 0.6;
    half3 base = c * 0.94h + half3(0.04h, 0.025h, 0.01h);
    half3 l = half3(min(leak * 0.85, 1.0));
    half3 fx = 1.0h - (1.0h - base) * (1.0h - l);
    return outc(mix(c, fx, k));
}

// Dreamy glow that slowly breathes in and out (10 s period).
FX(breathe) {
    float b = 0.5 + 0.5 * sin(u.time * 0.6283185);
    half3 c = tap(src, in.uv);
    return outc(glowOf(src, in.uv, float2((5.0 + 4.0 * b) * u.scale) / u.resolution, c, k_(u) * half(0.35 + 0.65 * b)));
}

// Old projected film: animated grain, flicker, gate weave, dust and scratches.
FX(old_film) {
    float2 p = in.pos.xy;
    half k = k_(u);
    float t = u.time;
    float frame = floor(t * 18.0);
    float2 weave = float2(hashu(uint2(uint(frame), 1u)) - 0.5, hashu(uint2(uint(frame), 2u)) - 0.5) * 0.0012;
    half3 c0 = tap(src, in.uv);
    half3 c = tap(src, in.uv + weave * float(k));
    half l = luma(c);
    half3 s = mix(half3(l), half3(dot(c, half3(0.393h, 0.769h, 0.189h)), dot(c, half3(0.349h, 0.686h, 0.168h)),
                                    dot(c, half3(0.272h, 0.534h, 0.131h))), 0.6h);
    s = mix(s, c, 0.25h);
    float flick = 0.94 + 0.06 * hashu(uint2(uint(frame), 3u));
    float g = hashpt(p / max(1.0, floor(u.scale)), frame) - 0.5;
    s = s * half(flick) + half(g) * 0.1h;
    // dust specks
    float2 dp = floor(p / (u.scale * 3.0));
    float dust = step(0.9993, hashu3(uint3(uint2(int2(dp) + 4096), uint(frame))));
    s = mix(s, half3(0.08h), half(dust) * 0.8h);
    // occasional vertical scratch
    float sx = hashu(uint2(uint(floor(t * 2.0)), 4u));
    float scr = step(0.6, hashu(uint2(uint(floor(t * 2.0)), 5u))) *
                (1.0 - smoothstep(0.0, 1.2 * u.scale, abs(p.x - sx * u.resolution.x)));
    s += half(scr) * 0.25h;
    s *= vignette(in.uv, 0.9);
    return outc(mix(c0, s, k));
}

// ================================================================ LIVE (procedural, ignore src)
// Shared rules for the gen_* scenes:
//  * light is mixed and accumulated in linear RGB, then tonemapped once (gTone: ACES fit,
//    gamma, +-0.5/1023 dither);
//  * time only enters through gCyc/gAng/gOff/gCirc with integer cycle counts, so every
//    motion is periodic in GP seconds: precision never degrades, and the host may wrap
//    u.time modulo GP without a visible seam;
//  * sizes are in units of the screen height; only AA widths are in pixels.

constant float GTAU = 6.28318530718;
constant float GP = 65536.0;

static inline uint gH(uint x) {                         // lowbias32 integer hash
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}
static inline float gCyc(float t, float n) { return fract(t * (n / GP)); }      // n whole cycles per GP
static inline float gAng(float t, float n) { return GTAU * gCyc(t, n); }
static inline float gOff(float t, float n) { return 256.0 * gCyc(t, n); }       // lattice drift, n/256 per s
static inline float2 gCirc(float t, float n, float r) {                           // drift on a closed loop
    float a = gAng(t, n);
    return r * float2(cos(a), sin(a));
}
static inline float3 gLin(float3 c) { return c * c * (0.2 + 0.8 * c); }            // cheap sRGB -> linear

// per-cell random bits (two 32-bit words)
static inline uint2 gCell(int2 c, uint salt) {
    uint h = gH(uint(c.x) * 0x9E3779B1u + gH(uint(c.y) ^ (salt * 0x85EBCA77u)));
    return uint2(h, gH(h ^ 0x5bd1e995u));
}
static inline float gB8(uint h, uint sh) { return float((h >> sh) & 255u) * (1.0 / 255.0); }

// gradient noise on a lattice that repeats every 256 units (so wrapped drifts are seamless)
static inline float2 gGr(int2 c, uint salt) {
    uint2 q = uint2(c) & 255u;
    uint h = gH(q.x | (q.y << 8) | (salt << 16));
    return float2(float(h & 0xffffu), float(h >> 16)) * (2.0 / 65535.0) - 1.0;
}
static inline float gN(float2 p, uint salt) {           // ~[-1,1], sd ~0.22
    float2 fl = floor(p);
    float2 f = p - fl;
    int2 i = int2(fl);
    float2 w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float a = dot(gGr(i, salt), f);
    float b = dot(gGr(i + int2(1, 0), salt), f - float2(1, 0));
    float c = dot(gGr(i + int2(0, 1), salt), f - float2(0, 1));
    float d = dot(gGr(i + int2(1, 1), salt), f - float2(1, 1));
    return 1.6 * mix(mix(a, b, w.x), mix(c, d, w.x), w.y);
}
static inline float gG1(int i, uint salt) {
    return float(gH((uint(i) & 255u) | (salt << 8)) & 0xffffu) * (2.0 / 65535.0) - 1.0;
}
static inline float gN1(float x, uint salt) {           // 1D gradient noise, ~[-1,1]
    float fl = floor(x);
    float f = x - fl;
    int i = int(fl);
    float w = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    return 2.0 * mix(gG1(i, salt) * f, gG1(i + 1, salt) * (f - 1.0), w);
}
static inline float gFbm(float2 p, int oct, uint salt) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < oct; i++) {
        s += a * gN(p, salt + uint(i));
        p = fmod(p * 2.0 + float2(19.1, 7.7), 256.0);
        a *= 0.5;
    }
    return s;
}
static inline half4 gTone(float3 c, float2 px) {
    c = max(c, 0.0);
    c = (c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14);
    c = pow(saturate(c), float3(1.0 / 2.2));
    c += (hashf(px) - 0.5) * (1.0 / 1023.0);
    return half4(half3(saturate(c)), 1.0h);
}
static inline float2 gRot(float2 p, float a) {
    float c = cos(a), s = sin(a);
    return float2(c * p.x - s * p.y, s * p.x + c * p.y);
}

// one star per cell (jittered inside the cell's middle 60%), energy-preserving AA
static inline float3 gStarLayer(float2 s, float t, float px, float cs, float dens, float rMax,
                                float gain, uint salt) {
    float2 gi = floor(s / cs);
    uint2 h = gCell(int2(gi), salt);
    if (gB8(h.y, 0) >= dens) return float3(0.0);
    float2 jit = float2(float(h.x & 0xffffu), float(h.x >> 16)) * (1.0 / 65535.0);
    float2 ctr = (gi + 0.2 + 0.6 * jit) * cs;
    float m = gB8(h.y, 8);
    float r = rMax * (0.3 + 0.7 * m * m);
    float sig = max(r, 0.6 * px);
    float e = exp(-distance_squared(s, ctr) / (sig * sig)) * (r * r) / (sig * sig);
    float temp = gB8(h.y, 16);
    float3 sc = temp < 0.22 ? float3(0.55, 0.68, 1.0) : (temp < 0.68 ? float3(1.0, 0.96, 0.92)
              : (temp < 0.9 ? float3(1.0, 0.80, 0.55) : float3(1.0, 0.58, 0.36)));
    float tw = 1.0 + 0.12 * sin(gAng(t, 6000.0 + floor(gB8(h.y, 24) * 20000.0)) + m * 40.0);
    return sc * e * gain * (0.12 + 3.0 * m * m * m * m) * tw;
}

// ---------------------------------------------------------------- Aurora
constant float3 AUR_PAL[9] = {
    // lower hem, body, crown (sRGB)
    float3(0.55, 1.00, 0.62), float3(0.16, 0.92, 0.52), float3(0.30, 0.38, 0.85),   // Green
    float3(0.80, 0.55, 1.00), float3(0.52, 0.30, 1.00), float3(0.92, 0.32, 0.62),   // Violet
    float3(0.95, 0.45, 0.70), float3(0.20, 0.95, 0.58), float3(0.62, 0.30, 0.95),   // Mixed
};

static inline float aurRange(float x) {                 // far mountain ridge, 0..~1
    float h = 0.0, a = 0.55, f = 1.1;
    for (int i = 0; i < 5; i++) {
        float n = 1.0 - abs(gN1(x * f + 3.7 * float(i), 100u + uint(i)));
        h += a * n * n;
        a *= 0.46; f *= 2.13;
    }
    return h;
}

static inline float3 aurSky(float2 q, float t, int st, float k, float px, float asp) {
    float y = q.y;
    float3 col = mix(float3(0.006, 0.016, 0.026), float3(0.0006, 0.0012, 0.004), smoothstep(0.12, 1.0, y));
    // stars, fading towards the horizon
    float sf = smoothstep(0.14, 0.45, y);
    if (sf > 0.0) {
        float3 s = gStarLayer(q, t, px, 0.016, 0.55, 0.00055, 1.0, 7u)
                 + gStarLayer(q + 3.1, t, px, 0.0085, 0.45, 0.0003, 0.7, 8u);
        col += s * sf * 0.8;
    }
    float3 cB = gLin(AUR_PAL[st * 3]), cM = gLin(AUR_PAL[st * 3 + 1]), cT = gLin(AUR_PAL[st * 3 + 2]);
    float3 acc = float3(0.0);
    for (int i = 0; i < 4; i++) {
        float fi = float(i);
        uint ui = uint(i);
        float x = q.x * (0.85 + 0.2 * fi) + fi * 13.7;
        float fold = gN(float2(x * 0.42 + gOff(t, 2.0 + fi), fi * 5.3), 40u + ui);
        float sx = x + 0.6 * fold;
        float base = 0.40 + 0.075 * fi + 0.09 * gN(float2(sx * 0.5 - gOff(t, 1.0), fi * 2.1 + 9.0), 50u + ui);
        float d = y - base;
        if (d < -0.05) continue;
        float lower = smoothstep(-0.03, 0.015, d);
        float tall = 0.16 + 0.08 * gN(float2(sx * 0.7 + gOff(t, 3.0), fi + 0.5), 60u + ui);
        float body = lower * exp(-max(d, 0.0) / tall * 1.4);
        // rays fan out slightly with height, like perspective towards the magnetic zenith
        float rx = sx - (q.x - 0.5 * asp) * 0.45 * max(d, 0.0);
        float r1 = gN(float2(rx * 16.0 + gOff(t, 7.0 + 2.0 * fi), d * 1.4), 70u + ui);
        float r2 = gN(float2(rx * 41.0 - gOff(t, 13.0), d * 2.5 + fi), 80u + ui);
        float rays = saturate(0.55 + 0.9 * r1 + 0.35 * r2);
        float patch = smoothstep(-0.35, 0.40, gN(float2(sx * 0.33 + gOff(t, 1.0) + fi * 3.3, 4.0 + fi), 90u + ui));
        float3 c = mix(cB, cM, smoothstep(-0.005, 0.05, d));
        c = mix(c, cT, smoothstep(0.07, 0.32, d));
        acc += c * body * mix(0.3, 1.0, rays) * patch * (1.0 - 0.17 * fi);
    }
    col += acc * (0.15 + 0.85 * k) * 0.55;
    // faint airglow the aurora casts on the lower sky
    col += cM * 0.010 * (0.3 + k) * exp(-max(y - 0.16, 0.0) * 6.0);
    return col;
}


// ---------------------------------------------------------------- Bokeh
constant float3 BOK_PAL[18] = {
    // bg top, bg haze, lights A, B, C, D (sRGB)
    float3(0.030, 0.026, 0.050), float3(0.30, 0.15, 0.10), float3(1.00, 0.62, 0.26), float3(1.00, 0.84, 0.60), float3(1.00, 0.34, 0.20), float3(0.70, 0.75, 0.80),   // Warm city
    float3(0.010, 0.022, 0.050), float3(0.08, 0.15, 0.28), float3(0.40, 0.70, 1.00), float3(0.80, 0.90, 1.00), float3(0.35, 0.42, 0.95), float3(1.00, 0.72, 0.42),   // Cool night
    float3(0.030, 0.018, 0.030), float3(0.22, 0.10, 0.08), float3(1.00, 0.76, 0.38), float3(1.00, 0.92, 0.76), float3(0.92, 0.22, 0.18), float3(0.35, 0.78, 0.45),   // Festive
};

static inline float bokDensity(float y) {               // y: 0 top .. 1 bottom
    return 0.10 + 0.9 * smoothstep(0.12, 0.62, y) * (1.0 - 0.35 * smoothstep(0.85, 1.05, y));
}

static inline float3 bokLayer(float2 q, float t, int st, float px, float cs, float rLo, float rHi,
                              float soft, float gain, float speedN, uint salt, float dens) {
    float2 g = q / cs;
    g.x += 64.0 * gCyc(t, speedN);                     // drift; cells repeat every 64 columns
    float2 gi = floor(g);
    float aa = px / cs;
    float3 acc = float3(0.0);
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            int2 c = int2(gi) + int2(i, j);
            uint2 h = gCell(int2(c.x & 63, c.y), salt);
            float yc = (float(c.y) + 0.5) * cs;
            if (gB8(h.y, 0) >= dens * bokDensity(yc)) continue;
            float2 jit = float2(float(h.x & 0xffffu), float(h.x >> 16)) * (1.0 / 65535.0);
            float ph = gB8(h.y, 8);
            float rs = gB8(h.y, 16);
            float cp = gB8(h.y, 24);
            float R = mix(rLo, rHi, rs * rs) / cs;
            float2 ctr = float2(c) + 0.08 + 0.84 * jit;
            ctr.y += 0.06 * sin(gAng(t, 400.0 + floor(ph * 300.0)) + ph * GTAU);
            float d = length(g - ctr);
            if (d > R + aa) continue;
            float e = soft * R + aa;
            float disc = 1.0 - smoothstep(R - e, R + 0.5 * aa, d);
            float x = d / R;
            float shape = disc * (0.62 + 0.38 * smoothstep(0.45, 0.98, x) + 0.05 * cos(x * 30.0) * x);
            // each light slowly breathes; some fade out completely and come back
            float life = smoothstep(-0.55, 0.6, sin(gAng(t, 900.0 + floor(cp * 700.0)) + ph * 23.0));
            float3 lc = cp < 0.42 ? BOK_PAL[st * 6 + 2] : (cp < 0.72 ? BOK_PAL[st * 6 + 3]
                      : (cp < 0.9 ? BOK_PAL[st * 6 + 4] : BOK_PAL[st * 6 + 5]));
            acc += gLin(lc) * shape * life * gain * (0.55 + 0.9 * fract(ph * 7.31));
        }
    }
    return acc;
}


// ---------------------------------------------------------------- Silk (gradient flow)
constant float3 SILK_PAL[16] = {
    // shadow, mid, light, highlight (sRGB)
    float3(0.07, 0.05, 0.20), float3(0.48, 0.18, 0.46), float3(0.98, 0.46, 0.38), float3(1.00, 0.80, 0.60),   // Dusk
    float3(0.01, 0.05, 0.16), float3(0.03, 0.26, 0.52), float3(0.12, 0.62, 0.74), float3(0.70, 0.92, 0.95),   // Ocean
    float3(0.22, 0.07, 0.12), float3(0.70, 0.30, 0.40), float3(0.97, 0.66, 0.62), float3(1.00, 0.90, 0.84),   // Rose
    float3(0.025, 0.025, 0.03), float3(0.12, 0.12, 0.14), float3(0.36, 0.37, 0.41), float3(0.86, 0.87, 0.90), // Graphite
};

static inline float silkH(float2 p, float2 o1, float2 o2, float2 o3, float a1, float a2) {
    float2 w = p + 0.32 * float2(gN(p * 0.8 + o1, 31u), gN(p * 0.8 + o2, 32u));
    float a = gN(w * 0.5 + o3, 33u);
    float h = sin(w.x * 1.7 + w.y * 3.1 + 2.6 * a + a1);
    h += 0.45 * sin(w.x * -1.1 + w.y * 5.0 + 1.8 * a + a2);
    return h;
}


// ---------------------------------------------------------------- Horizon (waves)
constant float3 WAV_PAL[18] = {
    // sky top, sky horizon, sun, mist, far layer, near layer (sRGB)
    float3(0.40, 0.58, 0.80), float3(0.93, 0.91, 0.87), float3(1.00, 0.94, 0.82), float3(0.80, 0.85, 0.90), float3(0.50, 0.66, 0.80), float3(0.03, 0.13, 0.25), // Ocean
    float3(0.62, 0.64, 0.76), float3(1.00, 0.86, 0.68), float3(1.00, 0.92, 0.74), float3(0.98, 0.80, 0.62), float3(0.92, 0.64, 0.45), float3(0.40, 0.17, 0.10), // Dunes
    float3(0.12, 0.11, 0.28), float3(0.98, 0.58, 0.45), float3(1.00, 0.80, 0.55), float3(0.80, 0.46, 0.52), float3(0.56, 0.33, 0.52), float3(0.06, 0.035, 0.11), // Dusk
};


// ---------------------------------------------------------------- Nebula
constant float3 NEB_PAL[12] = {
    // deep, mid, bright, accent (sRGB)
    float3(0.10, 0.03, 0.22), float3(0.62, 0.17, 0.56), float3(1.00, 0.60, 0.72), float3(0.30, 0.52, 1.00),   // Violet
    float3(0.01, 0.08, 0.12), float3(0.05, 0.45, 0.52), float3(0.60, 0.96, 0.86), float3(0.98, 0.58, 0.36),   // Teal
    float3(0.14, 0.03, 0.02), float3(0.82, 0.26, 0.06), float3(1.00, 0.76, 0.44), float3(0.42, 0.34, 0.88),   // Ember
};


// ---------------------------------------------------------------- Night sky (starfield)

// ---------------------------------------------------------------- Topographic
