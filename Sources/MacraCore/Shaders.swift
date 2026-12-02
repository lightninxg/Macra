/// Metal kernels, compiled at launch (no Xcode build step needed).
enum Shaders {
    static let source = """
#include <metal_stdlib>
using namespace metal;

constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);

// ---------------------------------------------------------------- sharpening

// Contrast-adaptive sharpening. Plain sharpening boosts every difference between neighbouring pixels,
// which on a compressed stream means boosting the block edges and ringing left by the encoder. This
// version sharpens gently where the picture is flat or soft and backs off where contrast is already
// high (real edges and compression damage alike), so it cannot overshoot.
static float adaptiveSharpen(float centre, float a, float b, float c, float d, float amount) {
    float lowest = min(centre, min(min(a, b), min(c, d)));
    float highest = max(centre, max(max(a, b), max(c, d)));
    float room = sqrt(saturate(min(lowest, 1.0 - highest) / max(highest, 1e-4)));
    float w = -room * 0.2 * saturate(amount / 1.5);
    return saturate((centre + (a + b + c + d) * w) / (1.0 + 4.0 * w));
}

// ---------------------------------------------------------------- resampling

struct Rect { float x, y, w, h; };   // source rectangle in source texels

// Downscale (or 1:1 crop) with a 4-tap tent filter; good up to about 4x reduction.
kernel void downscale(texture2d<float, access::sample> src,
                      texture2d<float, access::write> dst,
                      constant Rect &r [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    float2 ds = float2(dst.get_width(), dst.get_height());
    float2 ss = float2(src.get_width(), src.get_height());
    float2 scale = float2(r.w, r.h) / ds;
    float2 c = float2(r.x, r.y) + (float2(gid) + 0.5) * scale;
    float2 o = scale * 0.25;
    float4 v = src.sample(lin, (c + float2(-o.x, -o.y)) / ss, level(0))
             + src.sample(lin, (c + float2( o.x, -o.y)) / ss, level(0))
             + src.sample(lin, (c + float2(-o.x,  o.y)) / ss, level(0))
             + src.sample(lin, (c + float2( o.x,  o.y)) / ss, level(0));
    dst.write(v * 0.25, gid);
}

static float4 catmullRom(texture2d<float, access::sample> tex, float2 pos, float2 size) {
    float2 p1 = floor(pos - 0.5) + 0.5;
    float2 f = pos - p1;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 t0 = (p1 - 1.0) / size, t3 = (p1 + 2.0) / size, t12 = (p1 + w2 / w12) / size;
    float4 r = tex.sample(lin, float2(t0.x,  t0.y),  level(0)) * (w0.x  * w0.y)
             + tex.sample(lin, float2(t12.x, t0.y),  level(0)) * (w12.x * w0.y)
             + tex.sample(lin, float2(t3.x,  t0.y),  level(0)) * (w3.x  * w0.y)
             + tex.sample(lin, float2(t0.x,  t12.y), level(0)) * (w0.x  * w12.y)
             + tex.sample(lin, float2(t12.x, t12.y), level(0)) * (w12.x * w12.y)
             + tex.sample(lin, float2(t3.x,  t12.y), level(0)) * (w3.x  * w12.y)
             + tex.sample(lin, float2(t0.x,  t3.y),  level(0)) * (w0.x  * w3.y)
             + tex.sample(lin, float2(t12.x, t3.y),  level(0)) * (w12.x * w3.y)
             + tex.sample(lin, float2(t3.x,  t3.y),  level(0)) * (w3.x  * w3.y);
    return r;
}

// Upscale with a Catmull-Rom (bicubic) filter: sharper than bilinear at little cost.
kernel void upscale(texture2d<float, access::sample> src,
                    texture2d<float, access::write> dst,
                    constant Rect &r [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    float2 ds = float2(dst.get_width(), dst.get_height());
    float2 ss = float2(src.get_width(), src.get_height());
    float2 c = float2(r.x, r.y) + (float2(gid) + 0.5) * float2(r.w, r.h) / ds;
    dst.write(saturate(catmullRom(src, c, ss)), gid);
}

kernel void average2(texture2d<float, access::read> a,
                     texture2d<float, access::read> b,
                     texture2d<float, access::write> dst,
                     uint2 gid [[thread_position_in_grid]]) {
    dst.write((a.read(gid) + b.read(gid)) * 0.5, gid);
}

// ---------------------------------------------------------------- tile stitching

// Four overlapping tiles at (0,0), (ox,0), (0,oy), (ox,oy), each tw x th, feather-blended across the overlaps.
struct Stitch { int ox, oy, tw, th; };

kernel void stitch4(texture2d<float, access::read> t0,
                    texture2d<float, access::read> t1,
                    texture2d<float, access::read> t2,
                    texture2d<float, access::read> t3,
                    texture2d<float, access::write> dst,
                    constant Stitch &s [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int2 p = int2(gid);
    float wx = p.x < s.ox ? 1.0 : (p.x >= s.tw ? 0.0 : 1.0 - (float(p.x - s.ox) + 0.5) / float(s.tw - s.ox));
    float wy = p.y < s.oy ? 1.0 : (p.y >= s.th ? 0.0 : 1.0 - (float(p.y - s.oy) + 0.5) / float(s.th - s.oy));
    float4 v = float4(0);
    int2 lim = int2(s.tw - 1, s.th - 1);
    if (wx > 0 && wy > 0) v += wx * wy * t0.read(uint2(min(p, lim)));
    if (wx < 1 && wy > 0) v += (1 - wx) * wy * t1.read(uint2(clamp(p - int2(s.ox, 0), int2(0), lim)));
    if (wx > 0 && wy < 1) v += wx * (1 - wy) * t2.read(uint2(clamp(p - int2(0, s.oy), int2(0), lim)));
    if (wx < 1 && wy < 1) v += (1 - wx) * (1 - wy) * t3.read(uint2(clamp(p - int2(s.ox, s.oy), int2(0), lim)));
    dst.write(v, gid);
}
// ---------------------------------------------------------------- guided motion search
//
// A = previous frame, B = current frame, G = low-resolution guess of the frame halfway between them
// (from Apple's model). For each grid cell we look for the half-motion u such that
//     A(x - u)  ==  G(x)  ==  B(x + u)
// Vectors are stored in pixels of whichever image level the search runs on. Flow textures hold
// (u.x, u.y, cost, confidence).

constexpr sampler pix(coord::pixel, address::clamp_to_edge, filter::linear);

struct Search {
    float vecScale;      // multiply incoming vectors (unit change between levels)
    float cellScale;     // image pixels per grid cell
    float gridInScale;   // incoming-grid cells per outgoing-grid cell (0.5 when coming from the coarser level)
    float windowStep;    // image pixels between window samples
    int baseRadius;      // incoming vectors to try: -1 none (start from zero), 0 own, 1 own + 4 neighbours, 2 own + 8
    int offsetRadius;    // +-N pixel offsets tried around the cell's own vector
    int neighbourOffsetRadius;   // same, around the neighbours' vectors
    int windowRadius;    // window half-size in samples (max 4)
    int ca, cb, cg;      // channel holding A, B, G in their textures
    int tryZero;         // also try "not moving"
    float lambda;        // weight of the guide term (0 = ignore the guide)
    float mu;            // slight preference for shorter vectors, per guide pixel
    float zeta;          // preference for "not moving" (keeps HUDs and still scenery pixel-exact)
    float eta;           // preference for staying at the incoming vector, per pixel of offset
    float truncAB, truncG, oob, confScale;
    float unit;          // guide pixels per pixel of this level
};

kernel void hy_search(texture2d<float, access::sample> texA,
                      texture2d<float, access::sample> texB,
                      texture2d<float, access::sample> texG,
                      texture2d<float, access::read> flowIn,
                      texture2d<float, access::write> flowOut,
                      constant Search &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    const int2 neighbours[9] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1),
                                 int2(-1, -1), int2(1, -1), int2(-1, 1), int2(1, 1) };
    float2 size = float2(texA.get_width(), texA.get_height());
    float2 c = (float2(gid) + 0.5) * p.cellScale;
    int R = p.windowRadius;
    int n = 2 * R + 1;
    float gs[81];
    for (int wy = 0; wy < n; wy++)
        for (int wx = 0; wx < n; wx++)
            gs[wy * n + wx] = texG.sample(pix, c + float2(wx - R, wy - R) * p.windowStep)[p.cg];
    float inv = 1.0 / float(n * n);
    int2 inLim = int2(flowIn.get_width() - 1, flowIn.get_height() - 1);
    int2 parent = int2(float2(gid) * p.gridInScale);
    int bases = p.baseRadius <= 0 ? 1 : (p.baseRadius == 1 ? 5 : 9);
    int total = bases + ((p.tryZero != 0 && p.baseRadius >= 0) ? 1 : 0);
    float best = 1e9, bestConfIn = 0;
    float2 bestU = float2(0);
    float ownSum = 0, ownMin = 1e9, ownCount = 0;
    for (int k = 0; k < total; k++) {
        float2 base = float2(0);
        float confIn = 0;
        int orad = 0;
        if (k < bases) {
            if (p.baseRadius >= 0) {
                float4 f = flowIn.read(uint2(clamp(parent + neighbours[k], int2(0), inLim)));
                base = f.xy * p.vecScale;
                confIn = f.w;
            }
            orad = k == 0 ? p.offsetRadius : p.neighbourOffsetRadius;
        }
        for (int oy = -orad; oy <= orad; oy++) for (int ox = -orad; ox <= orad; ox++) {
            float2 off = float2(ox, oy);
            float2 u = base + off;
            float sab = 0, sag = 0, sbg = 0;
            for (int wy = 0; wy < n; wy++) for (int wx = 0; wx < n; wx++) {
                float2 q = c + float2(wx - R, wy - R) * p.windowStep;
                float2 qa = q - u, qb = q + u;
                float a = texA.sample(pix, qa)[p.ca];
                float b = texB.sample(pix, qb)[p.cb];
                float g = gs[wy * n + wx];
                bool ia = all(qa >= 0.0) && all(qa <= size);
                bool ib = all(qb >= 0.0) && all(qb <= size);
                sab += (ia && ib) ? abs(a - b) : p.oob;
                sag += ia ? abs(a - g) : p.oob;
                sbg += ib ? abs(b - g) : p.oob;
            }
            float match = min(sab * inv, p.truncAB) + p.lambda * min(min(sag, sbg) * inv, p.truncG);
            float cost = match + p.mu * p.unit * length(u) + p.eta * length(off)
                       + (dot(u, u) > 0.0625 ? p.zeta : 0.0);
            if (k == 0) { ownSum += match; ownMin = min(ownMin, match); ownCount += 1.0; }
            if (cost < best) { best = cost; bestU = u; bestConfIn = confIn; }
        }
    }
    // Confidence: how much better the best match is than its alternatives. Flat areas, where every
    // vector matches equally well, get ~0 and later borrow motion from confident neighbours.
    float conf = bestConfIn;
    if (p.offsetRadius > 0) conf = saturate((ownSum / ownCount - ownMin) / p.confScale);
    flowOut.write(float4(bestU, best, conf), gid);
}

// Confidence-weighted fill-in: unsure cells take the weighted average motion of their neighbourhood.
struct Fill { int radius; int step; float gain; };

kernel void hy_fill(texture2d<float, access::read> flowIn,
                    texture2d<float, access::write> flowOut,
                    constant Fill &p [[buffer(0)]],
                    uint2 gid [[thread_position_in_grid]]) {
    int2 lim = int2(flowIn.get_width() - 1, flowIn.get_height() - 1);
    float4 own = flowIn.read(gid);
    float2 sum = float2(0);
    float wsum = 0, norm = 0;
    for (int dy = -p.radius; dy <= p.radius; dy++) for (int dx = -p.radius; dx <= p.radius; dx++) {
        float4 v = flowIn.read(uint2(clamp(int2(gid) + int2(dx, dy) * p.step, int2(0), lim)));
        float sw = 1.0 / (1.0 + float(dx * dx + dy * dy));
        sum += sw * v.w * v.xy;
        wsum += sw * v.w;
        norm += sw;
    }
    float2 filled = wsum > 1e-5 ? sum / wsum : own.xy;
    float2 u = mix(filled, own.xy, own.w);
    float conf = max(own.w, p.gain * wsum / norm);
    flowOut.write(float4(u, own.z, conf), gid);
}

// Packs three single-channel images into one RGBA image at half size (first pyramid level).
kernel void hy_pack_down(texture2d<float, access::sample> a,
                         texture2d<float, access::sample> b,
                         texture2d<float, access::sample> g,
                         texture2d<float, access::write> dst,
                         uint2 gid [[thread_position_in_grid]]) {
    float2 q = float2(gid) * 2.0 + 1.0;     // centre of the 2x2 block: bilinear tap = box filter
    dst.write(float4(a.sample(pix, q).r, b.sample(pix, q).r, g.sample(pix, q).r, 1), gid);
}

kernel void hy_down(texture2d<float, access::sample> src,
                    texture2d<float, access::write> dst,
                    uint2 gid [[thread_position_in_grid]]) {
    dst.write(src.sample(pix, float2(gid) * 2.0 + 1.0), gid);
}

// One Lucas-Kanade step on the full-resolution frames: sub-pixel alignment of A(x-u) against B(x+u).
struct LK {
    float vecScale;      // incoming vectors -> full-resolution pixels
    float cellScale;     // full-resolution pixels per grid cell
    float windowStep;
    float maxStep;
    int windowRadius;
};

kernel void hy_lk(texture2d<float, access::sample> texA,
                  texture2d<float, access::sample> texB,
                  texture2d<float, access::read> flowIn,
                  texture2d<float, access::write> flowOut,
                  constant LK &p [[buffer(0)]],
                  uint2 gid [[thread_position_in_grid]]) {
    float2 u = flowIn.read(gid).xy * p.vecScale;
    float2 c = (float2(gid) + 0.5) * p.cellScale;
    float gxx = 0, gxy = 0, gyy = 0, bx = 0, by = 0, wsum = 0;
    for (int wy = -p.windowRadius; wy <= p.windowRadius; wy++) for (int wx = -p.windowRadius; wx <= p.windowRadius; wx++) {
        float2 q = c + float2(wx, wy) * p.windowStep;
        float2 qa = q - u, qb = q + u;
        float a = texA.sample(pix, qa).r, b = texB.sample(pix, qb).r;
        float2 g = 0.5 * float2(
            texA.sample(pix, qa + float2(1, 0)).r - texA.sample(pix, qa - float2(1, 0)).r
          + texB.sample(pix, qb + float2(1, 0)).r - texB.sample(pix, qb - float2(1, 0)).r,
            texA.sample(pix, qa + float2(0, 1)).r - texA.sample(pix, qa - float2(0, 1)).r
          + texB.sample(pix, qb + float2(0, 1)).r - texB.sample(pix, qb - float2(0, 1)).r);
        float d = a - b;
        float w = 1.0 / (abs(d) + 0.04);    // down-weight outliers (occlusions inside the window)
        gxx += w * g.x * g.x; gxy += w * g.x * g.y; gyy += w * g.y * g.y;
        bx += w * g.x * d; by += w * g.y * d; wsum += w;
    }
    float eps = 2e-4 * wsum;
    gxx += eps; gyy += eps;
    float det = gxx * gyy - gxy * gxy;
    float2 delta = float2(gyy * bx - gxy * by, gxx * by - gxy * bx) / det;
    delta = clamp(delta, float2(-p.maxStep), float2(p.maxStep));
    flowOut.write(float4(u + delta, 0, 0), gid);
}

// Per-cell trust in the rebuilt pixels, judged against the guide at 1/4 guide size:
//   x = share of the result taken from A (0.5 where both frames explain the guide, shifting to whichever
//       frame does where something is being covered or uncovered)
//   y = how much to fall back to the upscaled guide (neither frame explains this spot)
// Comparing 4x4 averages makes the guide's softness cancel out (blur keeps the local mean) while a missing
// or misplaced line or object still shows. The fallback is spread to neighbouring cells.
//   z = stillness: the two real frames are identical here, so their average is used as is
struct Trust { float flowToLevel, t1, t2, shareEps, cellFull, s1, s2; };

static float stillness(texture2d<float, access::sample> texA, texture2d<float, access::sample> texB,
                       float2 centre, float s1, float s2) {
    float d = 0;
    for (int dy = 0; dy < 8; dy++) for (int dx = 0; dx < 8; dx++) {
        float2 q = centre + float2(dx, dy) - 3.5;
        d += abs(texA.sample(pix, q).r - texB.sample(pix, q).r);
    }
    return 1.0 - smoothstep(s1, s2, d / 64.0);
}

kernel void hy_trust(texture2d<float, access::sample> pyr,
                     texture2d<float, access::read> flow,
                     texture2d<float, access::sample> fullA,
                     texture2d<float, access::sample> fullB,
                     texture2d<float, access::write> dst,
                     constant Trust &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    int2 lim = int2(dst.get_width() - 1, dst.get_height() - 1);
    float2 size = float2(pyr.get_width(), pyr.get_height());
    float fallback = 0, shareA = 0.5;
    for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) {
        int2 cq = clamp(int2(gid) + int2(dx, dy), int2(0), lim);
        float2 u = flow.read(uint2(cq)).xy * p.flowToLevel;
        float2 pc = float2(cq) + 0.5;
        float2 qa = pc - u, qb = pc + u;
        float a = pyr.sample(pix, qa).r, b = pyr.sample(pix, qb).g, g = pyr.read(uint2(cq)).b;
        bool ia = all(qa >= 0.0) && all(qa <= size);
        bool ib = all(qb >= 0.0) && all(qb <= size);
        float ea = ia ? abs(a - g) : 1.0, eb = ib ? abs(b - g) : 1.0;
        fallback = max(fallback, smoothstep(p.t1, p.t2, min(ea, eb)));
        if (dx == 0 && dy == 0) shareA = (eb * eb + p.shareEps) / (ea * ea + eb * eb + 2.0 * p.shareEps);
    }
    float still = stillness(fullA, fullB, (float2(gid) + 0.5) * p.cellFull, p.s1, p.s2);
    dst.write(float4(shareA, fallback, still, 1), gid);
}

// What the rebuilt frame would look like at guide resolution, compared with the guide itself:
// writes (guide - rebuilt) per guide pixel. Adding this back makes the coarse structure of the output come
// from the guide, while the fine detail still comes from the real frames.
struct LowDiff { float up; };   // full-resolution pixels per guide pixel

kernel void hy_lowdiff(texture2d<float, access::sample> texA,
                       texture2d<float, access::sample> texB,
                       texture2d<float, access::read> texG,
                       texture2d<float, access::sample> flow,
                       texture2d<float, access::sample> weights,
                       texture2d<float, access::write> dst,
                       constant LowDiff &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    float2 n = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 c = (float2(gid) + 0.5) * p.up;
    float2 u = flow.sample(lin, n).xy;
    float shareA = weights.sample(lin, n).x;
    float o = 0.25 * p.up;
    float a = 0, b = 0;
    for (int k = 0; k < 4; k++) {
        float2 q = c + float2((k & 1) ? o : -o, (k & 2) ? o : -o);
        a += texA.sample(pix, q - u).r;
        b += texB.sample(pix, q + u).r;
    }
    float rebuilt = mix(b, a, shareA) * 0.25;
    dst.write(float4(texG.read(gid).r - rebuilt, 0, 0, 0), gid);
}

// Builds one plane of the output frame: real pixels moved along the motion field, coarse structure
// corrected towards the guide, and the upscaled guide itself wherever the real pixels are not trusted.
struct Composite { float flowScale; int bicubic; float lowCorrect; };

kernel void hy_composite(texture2d<float, access::sample> texA,
                         texture2d<float, access::sample> texB,
                         texture2d<float, access::sample> texG,
                         texture2d<float, access::sample> flow,
                         texture2d<float, access::sample> weights,
                         texture2d<float, access::sample> lowdiff,
                         texture2d<float, access::write> dst,
                         constant Composite &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 pc = float2(gid) + 0.5;
    float2 n = pc / size;
    float4 w = weights.sample(lin, n);
    float2 u = flow.sample(lin, n).xy * p.flowScale * (1.0 - w.z);
    w.x = mix(w.x, 0.5, w.z);
    w.y *= 1.0 - w.z;
    float4 m = float4(0);
    if (w.y < 0.996) {
        float4 a, b;
        if (p.bicubic != 0) {
            a = catmullRom(texA, pc - u, size);
            b = catmullRom(texB, pc + u, size);
        } else {
            a = texA.sample(pix, pc - u);
            b = texB.sample(pix, pc + u);
        }
        m = mix(b, a, w.x);
        if (p.lowCorrect > 0) {
            float2 ls = float2(lowdiff.get_width(), lowdiff.get_height());
            m.r += p.lowCorrect * catmullRom(lowdiff, n * ls, ls).r;
        }
    }
    if (w.y > 0.004) {
        float2 gs = float2(texG.get_width(), texG.get_height());
        m = mix(m, catmullRom(texG, n * gs, gs), w.y);
    }
    dst.write(saturate(m), gid);
}

// ---------------------------------------------------------------- prediction (look-ahead)
//
// Builds the frame a fraction of a step AFTER the current frame B by pushing B further along its own motion.
// Unlike interpolation there is no second frame to check the result against, so the rule is conservative:
// a pixel is only moved where the motion is known to be right, and is otherwise shown exactly as in B.

// How badly "this content moved by 2c since the previous frame" explains the picture around y in B.
static float explainError(texture2d<float, access::sample> texA, texture2d<float, access::sample> texB, float2 y, float2 c) {
    float e = 0;
    for (int k = 0; k < 4; k++) {
        float2 o = float2((k & 1) ? 1.5 : -1.5, (k & 2) ? 1.5 : -1.5);
        e += abs(texA.sample(pix, y - 2.0 * c + o).r - texB.sample(pix, y + o).r);
    }
    return e * 0.25;
}

// Step 1, at half resolution: the motion of the content at each spot of B, chosen per pixel from the
// coarse motion field and its neighbouring cells (and "not moving") by which one explains that pixel best.
// This sharpens motion boundaries to pixel accuracy and records how well each pixel is explained.
// Output: (half-step motion in full-resolution pixels, error).
struct BFlow { float bias; };

kernel void hy_bflow(texture2d<float, access::sample> texA,
                     texture2d<float, access::sample> texB,
                     texture2d<float, access::sample> flow,
                     texture2d<float, access::write> dst,
                     constant BFlow &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    const int2 offs[8] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1), int2(-2, 0), int2(2, 0), int2(0, -2), int2(0, 2) };
    float2 full = float2(texB.get_width(), texB.get_height());
    float2 y = (float2(gid) + 0.5) * full / float2(dst.get_width(), dst.get_height());
    // The coarse field is stored where content is halfway between the frames: m = y - u.
    float2 u = flow.sample(lin, y / full).xy;
    for (int i = 0; i < 2; i++) u = flow.sample(lin, (y - u) / full).xy;
    float best = explainError(texA, texB, y, u);
    float2 bestU = u;
    float2 fs = float2(flow.get_width(), flow.get_height());
    int2 lim = int2(fs) - 1;
    int2 cell = int2((y - u) / full * fs);
    for (int k = 0; k < 8; k++) {
        float2 c = flow.read(uint2(clamp(cell + offs[k], int2(0), lim))).xy;
        float e = explainError(texA, texB, y, c) + p.bias;
        if (e < best) { best = e; bestU = c; }
    }
    float ez = explainError(texA, texB, y, float2(0)) + p.bias;
    if (ez < best) { best = ez; bestU = float2(0); }
    dst.write(float4(bestU, best, 0), gid);
}

// Step 2, at half resolution: decide how far each pixel may move. A pixel moves only if (a) the content
// there now and the content that would arrive there agree on the motion and (b) both are well explained.
// Thin or fast objects whose motion differs from their surroundings therefore stay whole, as they are in
// B, instead of being cut or erased. Output: (motion of the arriving content, trust 0-1).
struct BConf { float gain, t1, t2, agree1, agree2, fullW, fullH; };

kernel void hy_bconf(texture2d<float, access::sample> bflow,
                     texture2d<float, access::sample> weights,
                     texture2d<float, access::write> dst,
                     constant BConf &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    float2 n = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float2 full = float2(p.fullW, p.fullH);
    float4 here = bflow.sample(lin, n);                                   // content at this spot now
    float4 from = bflow.sample(lin, n - p.gain * here.xy / full);          // content that would arrive
    from = bflow.sample(lin, n - p.gain * from.xy / full);
    float agree = 1.0 - smoothstep(p.agree1, p.agree2, length(from.xy - here.xy));
    float explained = 1.0 - smoothstep(p.t1, p.t2, max(here.z, from.z));
    float still = weights.sample(lin, n).z;
    dst.write(float4(from.xy, agree * explained * (1.0 - still), 0), gid);
}

// Step 3, at half resolution: clean-up. Motion is averaged among trusted neighbours (removes pixel-level
// noise), and trust takes the lowest value nearby, so "do not move" zones grow by a pixel or two and
// edges stay clean instead of half-moved. Output: displacement in full-resolution pixels.
struct BSmooth { float gain; };

kernel void hy_bsmooth(texture2d<float, access::read> src,
                       texture2d<float, access::write> dst,
                       constant BSmooth &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    int2 lim = int2(src.get_width() - 1, src.get_height() - 1);
    float2 sum = float2(0);
    float wsum = 0, lowest = 1, around = 0;
    for (int dy = -2; dy <= 2; dy++) for (int dx = -2; dx <= 2; dx++) {
        float4 v = src.read(uint2(clamp(int2(gid) + int2(dx, dy), int2(0), lim)));
        sum += v.z * v.xy;
        wsum += v.z;
        around += v.z;
        if (abs(dx) <= 1 && abs(dy) <= 1) lowest = min(lowest, v.z);
    }
    float2 motion = wsum > 1e-3 ? sum / wsum : float2(0);
    // Also fade out where most of the neighbourhood is untrusted (isolated trusted specks do not move).
    float trust = lowest * smoothstep(0.4, 0.8, around / 25.0);
    dst.write(float4(p.gain * motion * trust, trust, 0), gid);
}

// Step 4, at full resolution: draw the current frame moved by that displacement.
struct Ahead { float flowScale; int bicubic; };

kernel void hy_ahead(texture2d<float, access::sample> texB,
                     texture2d<float, access::sample> disp,
                     texture2d<float, access::write> dst,
                     constant Ahead &p [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
    float2 size = float2(dst.get_width(), dst.get_height());
    float2 pc = float2(gid) + 0.5;
    float2 d = disp.sample(lin, pc / size).xy * p.flowScale;
    float4 b;
    if (p.bicubic != 0 && dot(d, d) > 0.0004) b = catmullRom(texB, pc - d, size);
    else b = texB.sample(pix, pc - d);
    dst.write(saturate(b), gid);
}

// ---------------------------------------------------------------- still areas and scene cuts

// Per 8x8 block: 1 where the two real frames are identical (still), 0 where anything changed.
struct StillMask { float s1, s2; };

kernel void still_mask(texture2d<float, access::sample> texA,
                       texture2d<float, access::sample> texB,
                       texture2d<float, access::write> dst,
                       constant StillMask &p [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
    dst.write(float4(stillness(texA, texB, (float2(gid) + 0.5) * 8.0, p.s1, p.s2)), gid);
}

// Replaces still areas of a generated frame with the average of the real frames (pixel-exact HUD/scenery).
kernel void still_apply(texture2d<float, access::read> gen,
                        texture2d<float, access::read> texA,
                        texture2d<float, access::read> texB,
                        texture2d<float, access::sample> mask,
                        texture2d<float, access::write> dst,
                        uint2 gid [[thread_position_in_grid]]) {
    float2 n = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float m = mask.sample(lin, n).r;
    dst.write(mix(gen.read(gid), 0.5 * (texA.read(gid) + texB.read(gid)), m), gid);
}

// Coarse grid of mean absolute difference between two frames; read back on the CPU to spot scene cuts.
kernel void diff_stats(texture2d<float, access::sample> texA,
                       texture2d<float, access::sample> texB,
                       texture2d<float, access::write> dst,
                       uint2 gid [[thread_position_in_grid]]) {
    float2 cell = float2(texA.get_width(), texA.get_height()) / float2(dst.get_width(), dst.get_height());
    float d = 0;
    for (int dy = 0; dy < 8; dy++) for (int dx = 0; dx < 8; dx++) {
        float2 q = (float2(gid) + (float2(dx, dy) + 0.5) / 8.0) * cell;
        d += abs(texA.sample(pix, q).r - texB.sample(pix, q).r);
    }
    dst.write(float4(d / 64.0), gid);
}

// ---------------------------------------------------------------- presentation

// Draws a 4:2:0 video frame (BT.709, video range) into an RGB drawable, scaled into a destination
// rectangle; everything outside the rectangle is black.
struct Present { float x, y, w, h; int bicubic; float brightness, contrast, saturation, sharpness, gamma, vibrance, temperature; };

kernel void present_nv12(texture2d<float, access::sample> texY,
                         texture2d<float, access::sample> texUV,
                         texture2d<float, access::write> dst,
                         constant Present &p [[buffer(0)]],
                         uint2 gid [[thread_position_in_grid]]) {
    float2 n = (float2(gid) + 0.5 - float2(p.x, p.y)) / float2(p.w, p.h);
    if (any(n < 0.0) || any(n > 1.0)) { dst.write(float4(0, 0, 0, 1), gid); return; }
    float2 ys = float2(texY.get_width(), texY.get_height());
    float y = p.bicubic != 0 ? catmullRom(texY, n * ys, ys).r : texY.sample(lin, n).r;
    if (p.sharpness > 0.0) {
        float2 t = 1.0 / ys;
        float a = texY.sample(lin, n + float2(t.x, 0)).r, b = texY.sample(lin, n - float2(t.x, 0)).r;
        float c = texY.sample(lin, n + float2(0, t.y)).r, d = texY.sample(lin, n - float2(0, t.y)).r;
        y = adaptiveSharpen(y, a, b, c, d, p.sharpness);
    }
    float2 c = texUV.sample(lin, n).rg;
    y = (y * 255.0 - 16.0) / 219.0;
    float cb = (c.x * 255.0 - 128.0) / 224.0, cr = (c.y * 255.0 - 128.0) / 224.0;
    float3 rgb = float3(y + 1.5748 * cr, y - 0.1873 * cb - 0.4681 * cr, y + 1.8556 * cb);
    rgb = (rgb - 0.5) * p.contrast + 0.5 + p.brightness;
    rgb = mix(float3(dot(rgb, float3(0.2126, 0.7152, 0.0722))), rgb, p.saturation);
    if (p.vibrance != 0.0) {
        // Vibrance: strengthen colour where there is little of it, leave already vivid colour alone.
        float spread = max(rgb.r, max(rgb.g, rgb.b)) - min(rgb.r, min(rgb.g, rgb.b));
        rgb = mix(float3(dot(rgb, float3(0.2126, 0.7152, 0.0722))), rgb, 1.0 + p.vibrance * (1.0 - saturate(spread)));
    }
    rgb *= float3(1.0 + 0.10 * p.temperature, 1.0, 1.0 - 0.10 * p.temperature);
    rgb = saturate(rgb);
    if (p.gamma != 1.0) rgb = pow(rgb, float3(1.0 / p.gamma));
    dst.write(float4(rgb, 1), gid);
}

// ---------------------------------------------------------------- picture settings baked into a frame
//
// The same adjustments the presentation kernel makes on the way to the screen, applied to the 4:2:0 frame
// itself so that a recording looks like what was shown. Brightness and contrast act on luma; contrast and
// colour scale chroma about its neutral point (which is what the RGB version works out to).

struct Adjust { float brightness, contrast, saturation, sharpness, gamma, vibrance, temperature; };

kernel void adjust_luma(texture2d<float, access::read> src,
                        texture2d<float, access::write> dst,
                        constant Adjust &p [[buffer(0)]],
                        uint2 gid [[thread_position_in_grid]]) {
    int2 lim = int2(src.get_width() - 1, src.get_height() - 1);
    int2 q = int2(gid);
    float y = src.read(gid).r;
    if (p.sharpness > 0.0) {
        float a = src.read(uint2(clamp(q + int2(1, 0), int2(0), lim))).r, b = src.read(uint2(clamp(q - int2(1, 0), int2(0), lim))).r;
        float c = src.read(uint2(clamp(q + int2(0, 1), int2(0), lim))).r, d = src.read(uint2(clamp(q - int2(0, 1), int2(0), lim))).r;
        y = adaptiveSharpen(y, a, b, c, d, p.sharpness);
    }
    float n = (y * 255.0 - 16.0) / 219.0;
    n = saturate((n - 0.5) * p.contrast + 0.5 + p.brightness);
    if (p.gamma != 1.0) n = pow(n, 1.0 / p.gamma);
    dst.write(float4((n * 219.0 + 16.0) / 255.0), gid);
}

kernel void adjust_chroma(texture2d<float, access::read> src,
                          texture2d<float, access::write> dst,
                          constant Adjust &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
    float2 c = (src.read(gid).rg - 128.0 / 255.0) * p.contrast * p.saturation;
    // Close equivalents of the on-screen vibrance and temperature, worked directly on the colour planes.
    if (p.vibrance != 0.0) c *= 1.0 + p.vibrance * (1.0 - saturate(length(c) * 3.0));
    c += float2(-0.045, 0.040) * p.temperature;     // towards blue (Cb) or red (Cr)
    dst.write(float4(saturate(c + 128.0 / 255.0), 0, 1), gid);
}

// ---------------------------------------------------------------- throughput calibration

struct Bench { int radius; };
kernel void bench_sad(texture2d<float, access::read> a,
                      texture2d<float, access::read> b,
                      texture2d<float, access::write> dst,
                      constant Bench &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    int2 lim = int2(a.get_width() - 1, a.get_height() - 1);
    float s = 0;
    for (int dy = -p.radius; dy <= p.radius; dy++)
        for (int dx = -p.radius; dx <= p.radius; dx++) {
            int2 q = clamp(int2(gid) + int2(dx, dy), int2(0), lim);
            int2 q2 = clamp(q + int2(3, 1), int2(0), lim);
            s += abs(a.read(uint2(q)).r - b.read(uint2(q2)).r);
        }
    dst.write(float4(s / float((2 * p.radius + 1) * (2 * p.radius + 1))), gid);
}
kernel void bench_sad_linear(texture2d<float, access::sample> a,
                      texture2d<float, access::sample> b,
                      texture2d<float, access::write> dst,
                      constant Bench &p [[buffer(0)]],
                      uint2 gid [[thread_position_in_grid]]) {
    float2 inv = 1.0 / float2(a.get_width(), a.get_height());
    float s = 0;
    for (int dy = -p.radius; dy <= p.radius; dy++)
        for (int dx = -p.radius; dx <= p.radius; dx++) {
            float2 q = (float2(gid) + float2(dx, dy) + 0.5) * inv;
            s += abs(a.sample(lin, q, level(0)).r - b.sample(lin, q + float2(3.3, 1.2) * inv, level(0)).r);
        }
    dst.write(float4(s / float((2 * p.radius + 1) * (2 * p.radius + 1))), gid);
}
"""
}
