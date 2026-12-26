// HydraDOM v2 — the Metal painter's one pipeline (2026-09-30).
//
//
// * Instanced quads: one `HInstance` per primitive, 4 strip vertices generated here.
// * Every instance lives in a *space* (`spaces[]`, a float4x4 local -> frame device px,
//   rebuilt each frame on the CPU from the layer transforms, the scroll offset of the
//   document / each scroller, and the device scale). Scrolling = a new space buffer;
//   the instance buffer is untouched.
// * Clips are a chain of rounded rects (`clips[]`, each with the inverse affine of its
//   space so the fragment can evaluate it in device px), anti-aliased like the fills.
// * Group opacity / blend modes / masks are offscreen layers composited by mode 9.
//
// Modes (`meta.x`):
//   0 fill          rounded-rect SDF (per-corner elliptical radii)
//   1 border        outer rounded rect minus inner, per side (meta.w side 0..3, 4 = all),
//                   style p1.x: 0 solid, 1 double, 2 groove, 3 ridge (inset/outset/dashes
//                   are resolved on the CPU)
//   2 outer shadow  Gaussian-blurred rounded rect (analytic), cut out of the border box
//   3 inset shadow  1 - blurred hole, inside the padding box
//   4 gradient      linear / radial / conic (record in `grads[]` at meta.w), tiled
//   5 image         texture(1), tiled, mipmapped
//   6 glyph         R8 atlas page p1.x, tinted
//   7 color glyph   RGBA atlas page p1.x
//   8 mask          R8 coverage texture(1) filled with colour or gradient (meta.w != 0)
//   9 composite     an offscreen layer texture(1) in frame device px, opacity, blend
//                   mode p1.x (backdrop texture(2)), optional mask texture(3)
//  10 line          text decoration: p1.x 0 solid, 1 double, 2 dotted, 3 dashed, 4 wavy
//  11 effects       simple's gloss rim (only with hydra.effects)
//  12 steel         the splash's brushed stainless glyphs (bevel from a blurred copy,
//                   anisotropic highlight, brush noise, one shimmer sweep)

#include <metal_stdlib>
using namespace metal;

struct HInstance {
    float4 bounds;   // quad rect in the space's local units (CSS px)
    float4 shape;    // primary shape rect
    float4 rx;       // corner radii x: tl tr br bl
    float4 ry;       // corner radii y
    float4 color;    // premultiplied
    float4 p0;
    float4 p1;
    float4 p2;
    uint4  meta;     // mode, space, clip, aux
};

struct HClip {
    float4 rect;
    float4 rx;
    float4 ry;
    float4 inv0;     // device px -> clip local: x' = a*x + c*y + tx ; y' = b*x + d*y + ty  (a b c d)
    float4 inv1;     // tx ty aa(local units per device px) _
    uint4  meta;     // parent (0 = none), flags (1 = inverted), _, _
};

struct HUniforms {
    float2 target;   // target size in px
    float2 origin;   // target's origin in frame device px (offscreen layers)
    float  scale;    // device px per CSS px
    float  time;
    float  effects;
    float  pad;
};

struct VOut {
    float4 position [[position]];
    float2 local;
    float2 dev;               // frame device px (for composite / clip / backdrop lookups)
    uint   iid [[flat]];
};

vertex VOut hydra2_vertex(uint vid [[vertex_id]],
                          uint iid [[instance_id]],
                          const device HInstance *insts [[buffer(0)]],
                          const device float4x4 *spaces [[buffer(1)]],
                          constant HUniforms &u [[buffer(2)]]) {
    HInstance inst = insts[iid];
    float2 corner = float2(float(vid & 1), float((vid >> 1) & 1));
    float2 local = inst.bounds.xy + corner * inst.bounds.zw;
    float4x4 m = spaces[inst.meta.y];
    float4 p = m * float4(local, 0.0, 1.0);
    uint mode = inst.meta.x;
    if ((mode == 6 || mode == 7) && abs(p.w - 1.0) < 1e-4) {
        // glyphs were rasterised on the device-pixel grid: snap the quad's origin to it
        // (the scroll offset can be fractional), all four corners by the same delta
        float4 o = m * float4(inst.bounds.xy, 0.0, 1.0);
        float2 snapped = float2(floor(o.x + 0.5), floor(o.y + 0.5));
        p.xy += snapped - o.xy;
    }
    float2 dev = p.xy / p.w;
    float2 t = dev - u.origin;
    VOut o;
    o.position = float4((t.x / u.target.x * 2.0 - 1.0) * p.w, (1.0 - t.y / u.target.y * 2.0) * p.w, 0.0, p.w);
    o.local = local;
    o.dev = dev;
    o.iid = iid;
    return o;
}

// ---------------------------------------------------------------------------------
// shapes

// Signed distance to a rounded rect with per-corner elliptical radii (tl tr br bl).
static float sd_round_rect(float2 p, float4 rect, float4 rx, float4 ry) {
    float2 h = rect.zw * 0.5;
    float2 q = p - (rect.xy + h);
    int idx = q.x < 0.0 ? (q.y < 0.0 ? 0 : 3) : (q.y < 0.0 ? 1 : 2);
    float2 r = float2(rx[idx], ry[idx]);
    float2 a = abs(q);
    float2 d = a - h;
    float2 e = a - (h - r);
    if (e.x > 0.0 && e.y > 0.0) {
        if (r.x <= 0.0 || r.y <= 0.0) return length(e);
        if (abs(r.x - r.y) < 1e-3) return length(e) - r.x;
        float k0 = length(e / r);
        float k1 = length(e / (r * r));
        return k0 * (k0 - 1.0) / max(k1, 1e-6);
    }
    return max(d.x, d.y);
}

static float aa_width(float2 local) {
    float2 fw = fwidth(local);
    return max(0.5 * (fw.x + fw.y), 1e-4);
}

static float coverage(float d, float aa) {
    return clamp(0.5 - d / aa, 0.0, 1.0);
}

static float clip_chain(const device HClip *clips, uint idx, float2 dev) {
    float c = 1.0;
    // a chain is short (nesting of overflow/clip boxes); bounded so a bad index can't spin
    for (int guard_ = 0; guard_ < 64 && idx != 0; guard_++) {
        HClip k = clips[idx];
        float2 l = float2(k.inv0.x * dev.x + k.inv0.z * dev.y + k.inv1.x,
                          k.inv0.y * dev.x + k.inv0.w * dev.y + k.inv1.y);
        float d = sd_round_rect(l, k.rect, k.rx, k.ry);
        float cv = coverage(d, k.inv1.z);
        if ((k.meta.y & 1u) != 0u) cv = 1.0 - cv;
        c *= cv;
        if (c <= 0.0) return 0.0;
        idx = k.meta.x;
    }
    return c;
}

// ---------------------------------------------------------------------------------
// shadows: Evan Wallace's analytic blurred rounded box (x integrated with erf, y sampled)

static float gaussian(float x, float sigma) {
    return exp(-(x * x) / (2.0 * sigma * sigma)) / (2.5066282746 * sigma);
}

static float2 erf2(float2 x) {
    float2 s = sign(x), a = abs(x);
    x = 1.0 + (0.278393 + (0.230389 + 0.078108 * (a * a)) * a) * a;
    x *= x;
    return s - s / (x * x);
}

static float shadow_x(float x, float y, float sigma, float corner, float2 half_) {
    float delta = min(half_.y - corner - abs(y), 0.0);
    float curved = half_.x - corner + sqrt(max(0.0, corner * corner - delta * delta));
    float2 integral = 0.5 + 0.5 * erf2((x + float2(-curved, curved)) * (0.70710678 / sigma));
    return integral.y - integral.x;
}

static float blurred_box(float2 p, float4 rect, float corner, float sigma) {
    float2 half_ = rect.zw * 0.5;
    float2 pt = p - (rect.xy + half_);
    corner = min(corner, min(half_.x, half_.y));
    float low = pt.y - half_.y;
    float high = pt.y + half_.y;
    float start = clamp(-3.0 * sigma, low, high);
    float end = clamp(3.0 * sigma, low, high);
    float step = (end - start) / 6.0;
    float y = start + step * 0.5;
    float v = 0.0;
    for (int i = 0; i < 6; i++) {
        v += shadow_x(pt.x, pt.y - y, sigma, corner, half_) * gaussian(y, sigma) * step;
        y += step;
    }
    return v;
}

static float corner_radius_at(float2 p, float4 rect, float4 r) {
    float2 q = p - (rect.xy + rect.zw * 0.5);
    int idx = q.x < 0.0 ? (q.y < 0.0 ? 0 : 3) : (q.y < 0.0 ? 1 : 2);
    return r[idx];
}

// ---------------------------------------------------------------------------------
// gradients: record = [type, stops, repeating, _], [geometry], then per stop
// [premultiplied colour], [offset, _, _, _]

static float4 gradient_color(const device float4 *g, uint at, float2 p) {
    float4 head = g[at];
    float4 geo = g[at + 1];
    int type = int(head.x + 0.5);
    int n = int(head.y + 0.5);
    float t;
    if (type == 0) {
        float2 s = geo.xy, e = geo.zw;
        float2 d = e - s;
        t = dot(p - s, d) / max(dot(d, d), 1e-6);
    } else if (type == 1) {
        float2 q = (p - geo.xy) / max(geo.zw, float2(1e-4));
        t = length(q);
    } else {
        float2 q = p - geo.xy;
        float ang = atan2(q.x, -q.y) - geo.z;        // 0 at the top, clockwise (y down)
        t = fract(ang / 6.2831853);
    }
    if (n <= 0) return float4(0.0);
    // head.w = 1: a pixel centre exactly on a stop takes the colour after it, as WebKit's CGGradient does
    // (2026-12-24: a 45deg stripe edge lands on pixel centres; without the nudge float error put it one
    // device px late). The nudge is 1/65536 of the gradient line. HYDRADOM_GRADIENT_TIE_LEGACY=1 = head.w 0.
    if (head.w > 0.5) t += 1.0 / 65536.0;
    float first = g[at + 3].x;
    float last = g[at + 1 + 2 * n].x;
    if (head.z > 0.5 && last - first > 1e-5) {
        float span = last - first;
        t = first + (t - first - span * floor((t - first) / span));
    }
    float4 prevC = g[at + 2];
    float prevO = g[at + 3].x;
    if (t <= prevO) return prevC;
    for (int i = 1; i < n && i < 256; i++) {
        float4 c = g[at + 2 + 2 * i];
        float o = g[at + 3 + 2 * i].x;
        if (t <= o) {
            float k = (o - prevO) > 1e-6 ? (t - prevO) / (o - prevO) : 1.0;
            float h = g[at + 3 + 2 * i].y;           // colour hint (0..1 of the span), 0.5 = none
            if (h > 0.0 && h < 1.0 && abs(h - 0.5) > 1e-3) k = pow(k, log(0.5) / log(h));
            return mix(prevC, c, k);
        }
        prevC = c; prevO = o;
    }
    return prevC;
}

// Tile-local position (and whether the point is inside a tile) for background tiling.
// p0 = tile rect (x, y, w, h), p1 = (gap x, gap y, repeat x, repeat y)
static float3 tile_pos(float2 p, float4 tile, float4 rep) {
    float2 rel = p - tile.xy;
    float2 period = tile.zw + rep.xy;
    float2 m = rel;
    if (rep.z > 0.5) m.x = rel.x - period.x * floor(rel.x / max(period.x, 1e-4));
    if (rep.w > 0.5) m.y = rel.y - period.y * floor(rel.y / max(period.y, 1e-4));
    float inside = (m.x >= 0.0 && m.y >= 0.0 && m.x <= tile.z && m.y <= tile.w) ? 1.0 : 0.0;
    return float3(m, inside);
}

// ---------------------------------------------------------------------------------
// blend modes (Compositing and Blending Level 1), on unpremultiplied colour

static float3 blend_soft_light(float3 b, float3 s) {
    float3 d = select(sqrt(b), ((16.0 * b - 12.0) * b + 4.0) * b, b <= 0.25);
    return select(b + (2.0 * s - 1.0) * (d - b), b - (1.0 - 2.0 * s) * b * (1.0 - b), s <= 0.5);
}

static float lum(float3 c) { return dot(c, float3(0.3, 0.59, 0.11)); }
static float3 clip_color(float3 c) {
    float l = lum(c), n = min(c.r, min(c.g, c.b)), x = max(c.r, max(c.g, c.b));
    if (n < 0.0) c = l + (c - l) * l / max(l - n, 1e-6);
    if (x > 1.0) c = l + (c - l) * (1.0 - l) / max(x - l, 1e-6);
    return c;
}
static float3 set_lum(float3 c, float l) { return clip_color(c + (l - lum(c))); }
static float sat(float3 c) { return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b)); }
static float3 set_sat(float3 c, float s) {
    float mx = max(c.r, max(c.g, c.b)), mn = min(c.r, min(c.g, c.b));
    if (mx - mn <= 1e-6) return float3(0.0);
    return (c - mn) * s / (mx - mn);
}

static float3 blend(int mode, float3 b, float3 s) {
    switch (mode) {
        case 1: return b * s;                                                        // multiply
        case 2: return b + s - b * s;                                                // screen
        case 3: return select(2.0 * s * b, 1.0 - 2.0 * (1.0 - s) * (1.0 - b), b > 0.5); // overlay
        case 4: return min(b, s);                                                    // darken
        case 5: return max(b, s);                                                    // lighten
        case 6: return select(min(1.0, b / max(1.0 - s, 1e-6)), float3(1.0), s >= 1.0) * step(1e-6, b); // color-dodge
        case 7: return select(1.0 - min(1.0, (1.0 - b) / max(s, 1e-6)), float3(0.0), s <= 0.0) * (1.0 - step(1.0 - 1e-6, b)) + step(1.0 - 1e-6, b); // color-burn
        case 8: return select(2.0 * s * b, 1.0 - 2.0 * (1.0 - s) * (1.0 - b), s > 0.5); // hard-light
        case 9: return blend_soft_light(b, s);                                      // soft-light
        case 10: return abs(b - s);                                                  // difference
        case 11: return b + s - 2.0 * b * s;                                         // exclusion
        case 12: return set_lum(set_sat(s, sat(b)), lum(b));                         // hue
        case 13: return set_lum(set_sat(b, sat(s)), lum(b));                         // saturation
        case 14: return set_lum(s, lum(b));                                          // color
        case 15: return set_lum(b, lum(s));                                          // luminosity
        case 16: return min(float3(1.0), b + s);                                     // plus-lighter
        default: return s;
    }
}

// ---------------------------------------------------------------------------------

fragment float4 hydra2_fragment(VOut in [[stage_in]],
                                const device HInstance *insts [[buffer(0)]],
                                const device HClip *clips [[buffer(3)]],
                                const device float4 *grads [[buffer(4)]],
                                constant HUniforms &u [[buffer(2)]],
                                texture2d<float> tex [[texture(1)]],
                                texture2d<float> backdrop [[texture(2)]],
                                texture2d<float> maskTex [[texture(3)]],
                                array<texture2d<float>, 8> pages [[texture(4)]],
                                sampler smp [[sampler(0)]],
                                sampler nearest [[sampler(1)]],
                                sampler wrap [[sampler(2)]]) {
    HInstance inst = insts[in.iid];
    uint mode = inst.meta.x;
    float2 p = in.local;
    float clipCov = clip_chain(clips, inst.meta.z, in.dev);
    if (clipCov <= 0.0) discard_fragment();
    float aa = aa_width(p);
    float4 outc = float4(0.0);

    switch (mode) {
    case 0: {
        float d = sd_round_rect(p, inst.shape, inst.rx, inst.ry);
        outc = inst.color * coverage(d, aa);
        break;
    }
    case 1: {
        float4 w = inst.p0;  // t r b l
        float outer = coverage(sd_round_rect(p, inst.shape, inst.rx, inst.ry), aa);
        float4 inner = float4(inst.shape.x + w.w, inst.shape.y + w.x,
                              inst.shape.z - w.w - w.y, inst.shape.w - w.x - w.z);
        float in_ = 0.0;
        if (inner.z > 0.0 && inner.w > 0.0) {
            float4 irx = max(inst.rx - float4(w.w, w.y, w.y, w.w), 0.0);
            float4 iry = max(inst.ry - float4(w.x, w.x, w.z, w.z), 0.0);
            in_ = coverage(sd_round_rect(p, inner, irx, iry), aa);
        }
        float cov = outer * (1.0 - in_);
        if (cov <= 0.0) discard_fragment();
        // which side this pixel belongs to: the smallest normalised depth into the band
        float big = 1e9;
        float tt = w.x > 0.0 ? (p.y - inst.shape.y) / w.x : big;
        float tr = w.y > 0.0 ? (inst.shape.x + inst.shape.z - p.x) / w.y : big;
        float tb = w.z > 0.0 ? (inst.shape.y + inst.shape.w - p.y) / w.z : big;
        float tl = w.w > 0.0 ? (p.x - inst.shape.x) / w.w : big;
        uint side = 0; float t = tt;
        if (tr < t) { t = tr; side = 1; }
        if (tb < t) { t = tb; side = 2; }
        if (tl < t) { t = tl; side = 3; }
        uint want = inst.meta.w;
        if (want != 4 && want != side) discard_fragment();
        int style = int(inst.p1.x + 0.5);
        float4 c = inst.color;
        if (style == 1) {            // double: outer and inner thirds
            float wd = w[side];
            float depth = t * wd;
            float third = wd / 3.0;
            float band = (depth < third) ? clamp((third - depth) / aa + 0.5, 0.0, 1.0)
                                         : clamp((depth - (wd - third)) / aa + 0.5, 0.0, 1.0);
            cov *= band;
        } else if (style == 2 || style == 3) {   // groove / ridge: halves of two shades
            c = (t < 0.5) ? inst.color : inst.p2;
        }
        outc = c * cov;
        break;
    }
    case 2: {
        float sigma = inst.p1.x;
        float v;
        if (sigma < 0.05) {
            v = coverage(sd_round_rect(p, inst.shape, inst.rx, inst.ry), aa);
        } else {
            v = blurred_box(p, inst.shape, corner_radius_at(p, inst.shape, inst.rx), sigma);
        }
        // an outer shadow is never painted under its own border box
        float inBox = coverage(sd_round_rect(p, inst.p0, inst.p2, inst.p2), aa);
        outc = inst.color * clamp(v, 0.0, 1.0) * (1.0 - inBox);
        break;
    }
    case 3: {
        float inside = coverage(sd_round_rect(p, inst.shape, inst.rx, inst.ry), aa);
        float sigma = inst.p1.x;
        float hole;
        if (inst.p0.z <= 0.0 || inst.p0.w <= 0.0) {
            hole = 0.0;
        } else if (sigma < 0.05) {
            float r = inst.p1.y;
            hole = coverage(sd_round_rect(p, inst.p0, float4(r), float4(r)), aa);
        } else {
            hole = blurred_box(p, inst.p0, inst.p1.y, sigma);
        }
        outc = inst.color * inside * clamp(1.0 - hole, 0.0, 1.0);
        break;
    }
    case 4: {
        float inside = coverage(sd_round_rect(p, inst.shape, inst.rx, inst.ry), aa);
        float3 tp = tile_pos(p, inst.p0, inst.p1);
        if (tp.z <= 0.0) discard_fragment();
        outc = gradient_color(grads, inst.meta.w, tp.xy) * inside;
        break;
    }
    case 5: {
        float inside = coverage(sd_round_rect(p, inst.shape, inst.rx, inst.ry), aa);
        float3 tp = tile_pos(p, inst.p0, inst.p1);
        if (tp.z <= 0.0) discard_fragment();
        float2 f = tp.xy / max(inst.p0.zw, float2(1e-4));
        float2 uv = inst.p2.xy + f * (inst.p2.zw - inst.p2.xy);
        // gradients from the unwrapped coordinate, so the wrap never picks the smallest mip
        float2 uvc = inst.p2.xy + ((p - inst.p0.xy) / max(inst.p0.zw, float2(1e-4))) * (inst.p2.zw - inst.p2.xy);
        float4 s = (inst.meta.w & 1u) != 0u ? tex.sample(nearest, uv)
                 : tex.sample(smp, uv, gradient2d(dfdx(uvc), dfdy(uvc)));
        outc = s * inst.color.a * inside;
        break;
    }
    case 6: {
        int page = clamp(int(inst.p1.x + 0.5), 0, 7);
        float2 uv = inst.p2.xy + ((p - inst.bounds.xy) / max(inst.bounds.zw, float2(1e-4))) * (inst.p2.zw - inst.p2.xy);
        float a = pages[page].sample(nearest, uv).r;
        outc = inst.color * a;
        break;
    }
    case 7: {
        int page = clamp(int(inst.p1.x + 0.5), 0, 7);
        float2 uv = inst.p2.xy + ((p - inst.bounds.xy) / max(inst.bounds.zw, float2(1e-4))) * (inst.p2.zw - inst.p2.xy);
        outc = pages[page].sample(smp, uv) * inst.color.a;
        break;
    }
    case 8: {
        float2 uv = inst.p2.xy + ((p - inst.bounds.xy) / max(inst.bounds.zw, float2(1e-4))) * (inst.p2.zw - inst.p2.xy);
        float a = tex.sample(smp, uv).r;
        float4 c = inst.meta.w != 0 ? gradient_color(grads, inst.meta.w, p) * inst.color.a : inst.color;
        outc = c * a;
        break;
    }
    case 9: {
        // p0 = the layer texture's rect in frame device px; p1 = (blend, mask, luminance, kind)
        // kind 0 the layer, 1 a drop shadow of it (tinted alpha, offset p2.xy), 2 a filtered
        // backdrop copy; meta.w = colour matrix (5 float4 in `grads`), 0 = none
        int kind = int(inst.p1.w + 0.5);
        float2 uv = (in.dev - inst.p0.xy - (kind == 1 ? inst.p2.xy : float2(0.0))) / max(inst.p0.zw, float2(1.0));
        float4 s = tex.sample(nearest, uv);
        if (inst.meta.w != 0) {
            uint m = inst.meta.w;
            float a = s.a;
            float4 c = a > 0.0 ? float4(s.rgb / a, a) : float4(0.0);
            float4 r = float4(dot(grads[m].xyzw, c), dot(grads[m + 1].xyzw, c),
                              dot(grads[m + 2].xyzw, c), dot(grads[m + 3].xyzw, c)) + grads[m + 4];
            r = clamp(r, 0.0, 1.0);
            s = float4(r.rgb * r.a, r.a);
        }
        if (kind == 1) { outc = inst.color * s.a; break; }
        s *= inst.color.a;
        if (inst.p1.y > 0.5) {
            float4 m = maskTex.sample(nearest, uv);
            s *= (inst.p1.z > 0.5) ? lum(m.rgb) : m.a;   // luminance or alpha mask
        }
        int bm = int(inst.p1.x + 0.5);
        if (bm == 0 || kind == 2) { outc = s; break; }
        // blend modes draw with hardware blending off: the result replaces the target, so
        // the backdrop (a copy of the target under the layer, same rect) is mixed in here
        float4 b = backdrop.sample(nearest, uv);
        s *= clipCov;
        float as = s.a, ab = b.a;
        float3 cs = as > 0.0 ? s.rgb / as : float3(0.0);
        float3 cb = ab > 0.0 ? b.rgb / ab : float3(0.0);
        float3 mixed = clamp(blend(bm, cb, cs), 0.0, 1.0);
        float3 co = s.rgb * (1.0 - ab) + b.rgb * (1.0 - as) + as * ab * mixed;
        float ao = as + ab - as * ab;
        return float4(co, ao);
    }
    case 10: {
        // decoration line: shape = the line box (x, y, w, thickness)
        int style = int(inst.p1.x + 0.5);
        float th = inst.shape.w;
        float along = p.x - inst.shape.x;
        float across = p.y - inst.shape.y;
        float cov = 0.0;
        if (style == 4) {            // wavy: a sine around the centre line
            float amp = max(th, 1.0);
            float wl = max(th * 4.0, 4.0);
            float yc = th * 0.5 + amp * sin(along / wl * 6.2831853);
            cov = coverage(abs(across - yc) - th * 0.5, aa);
            cov *= coverage(-min(along, inst.shape.z - along), aa);
        } else {
            float box = sd_round_rect(p, inst.shape, float4(0.0), float4(0.0));
            cov = coverage(box, aa);
            if (style == 1) {        // double: two lines th apart, each th thick (shape spans 3 th)
                float third = th / 3.0;
                cov *= (across < third || across > 2.0 * third) ? 1.0 : 0.0;
            } else if (style == 2) { // dotted: squares th wide every 2 th
                float per = max(th * 2.0, 2.0 * aa);
                cov *= (fmod(along, per) < per * 0.5) ? 1.0 : 0.0;
            } else if (style == 3) { // dashed: 3 th on, 3 th off... WebKit iOS uses 2:1
                float per = max(th * 3.0, 3.0 * aa);
                cov *= (fmod(along, per) < per * (2.0 / 3.0)) ? 1.0 : 0.0;
            }
        }
        outc = inst.color * cov;
        break;
    }
    case 11: {
        // simple's gloss rim (hydra.effects): a highlight just inside the top edge
        float d = sd_round_rect(p, inst.shape, inst.rx, inst.ry);
        float inside = coverage(d, aa);
        float rim = 1.0 - smoothstep(0.0, 1.8, -d);
        float sheen = 1.0 - clamp((p.y - inst.shape.y) / max(inst.shape.w, 1.0), 0.0, 1.0);
        float a = inside * (rim * 0.22 + sheen * sheen * sheen * 0.08) * inst.color.a;
        outc = float4(a, a, a, a);
        break;
    }
    case 12: {
        // brushed stainless steel. Sharp glyph = coverage; a blurred copy of it (`shape`
        // quad, uv `rx`, page p1.z) is a height field whose slope is the bevel. `ry` = the
        // text block (the shimmer crosses its diagonal); `color` / `p0` = dark / light
        // steel; record at meta.w: spec colour, (delay, duration, width, dark), light, rim band (lo, hi).
        int pg = clamp(int(inst.p1.x + 0.5), 0, 7);
        int bp = clamp(int(inst.p1.z + 0.5), 0, 7);
        float2 f = (p - inst.bounds.xy) / max(inst.bounds.zw, float2(1e-4));
        float a = pages[pg].sample(smp, inst.p2.xy + f * (inst.p2.zw - inst.p2.xy)).r;
        if (a <= 0.002) discard_fragment();
        float2 fb = (p - inst.shape.xy) / max(inst.shape.zw, float2(1e-4));
        float2 buv = inst.rx.xy + fb * (inst.rx.zw - inst.rx.xy);
        float2 tx = 1.5 / float2(pages[bp].get_width(), pages[bp].get_height());
        float h = pages[bp].sample(smp, buv).r;
        float hl = pages[bp].sample(smp, buv - float2(tx.x, 0.0)).r;
        float hr = pages[bp].sample(smp, buv + float2(tx.x, 0.0)).r;
        float hu = pages[bp].sample(smp, buv - float2(0.0, tx.y)).r;
        float hd = pages[bp].sample(smp, buv + float2(0.0, tx.y)).r;
        float2 g = float2(hr - hl, hd - hu);                 // y down
        float3 N = normalize(float3(-g * 3.4, 1.0));
        uint m = inst.meta.w;
        float4 spec = grads[m];
        float4 sh = grads[m + 1];
        float4 lt = grads[m + 2];
        bool dark = sh.w > 0.5;
        float2 q = (p - inst.ry.xy) / max(inst.ry.zw, float2(1.0));   // 0..1 over the block
        float3 lo = inst.color.rgb / max(inst.color.a, 1e-3);
        float3 hi = inst.p0.rgb / max(inst.p0.a, 1e-3);
        // reflected environment: soft horizontal bands, bent by the bevel
        float env = 0.5 + 0.5 * sin((q.y + N.y * 0.45) * 5.4 + 0.75);
        env = 0.65 * env + 0.35 * (0.5 + 0.5 * sin((q.y * 2.3 - N.x * 0.3) * 3.1 + 2.2));
        float3 albedo = mix(lo, hi, pow(env, 1.25));
        // vertical brush lines: noise that changes across x, barely along y
        float2 dv = in.dev;
        float n1 = fract(sin(floor(dv.x * 0.85) * 12.9898) * 43758.5453);
        float n2 = fract(sin((floor(dv.x * 0.29) + 17.0) * 78.233) * 43758.5453);
        float streak = 0.86 + 0.14 * sin(dv.y * 0.017 + n2 * 6.2831853);
        albedo *= 1.0 + ((n1 * 0.55 + n2 * 0.45) - 0.5) * 0.13 * streak;
        // anisotropic highlight (Kajiya-Kay, tangent = brush direction, vertical)
        float3 L = normalize(float3(lt.x - q.x, lt.y - q.y, lt.z));
        float3 H = normalize(L + float3(0.0, 0.0, 1.0));
        float3 T = normalize(float3(0.0, 1.0, 0.0) - N * N.y);
        float th = dot(T, H);
        float aniso = pow(sqrt(max(0.0, 1.0 - th * th)), 90.0);
        float diffuse = clamp(dot(N, L) * 0.5 + 0.5, 0.0, 1.0);
        float3 col = albedo * (0.70 + 0.40 * diffuse) + spec.rgb * aniso * lt.w;
        // bevel rim: the edge facing the light catches it, the far edge falls off; the rim band's
        // height-field range is the record's fourth float4 (0.30..0.92 = boot.js's soft rim)
        float4 ed = grads[m + 3];
        float edge = 1.0 - smoothstep(ed.x, ed.y, h);
        float2 gl = length(g) > 1e-5 ? normalize(g) : float2(0.0);
        float facing = dot(-gl, normalize(float2(-0.45, -0.89)));
        col += edge * max(facing, 0.0) * (dark ? 0.42 : 0.22);
        col -= edge * max(-facing, 0.0) * (dark ? 0.22 : 0.18);
        // the one shimmer: a bright band across the block's diagonal, top-left to bottom-right
        float t = (u.time - sh.x) / max(sh.y, 1e-3);
        if (t > 0.0 && t < 1.0) {
            float e = t * t * (3.0 - 2.0 * t);
            float s = (q.x + q.y) * 0.5 + N.x * 0.03 + N.y * 0.03;
            float c = mix(-0.2, 1.2, e);
            float k = (s - c) / max(sh.z, 1e-3);
            float band = exp(-k * k);
            // spec is premultiplied: its alpha is the shimmer's strength
            col += spec.rgb * band * (0.42 + 0.26 * N.z + edge * 0.26);
        }
        col = clamp(col, 0.0, 1.0);
        outc = float4(col * a, a);
        break;
    }
    default:
        discard_fragment();
    }
    return outc * clipCov;
}

// Blit of the composited frame / readback helpers are plain blits; nothing else here.
