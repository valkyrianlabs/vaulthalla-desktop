import CryptoKit
import Foundation
import Metal

/// The Metal source. `tools/flow/build-shaders.sh` compiles it ahead of time where the Metal toolchain is installed
/// (release builds); without the result it is compiled when the first view appears, off the main thread: under a second
/// the first time, then tens of milliseconds from the system's cache. Source in Swift rather than a `.metal` file on
/// purpose: `swift build` doesn't compile those, and Xcode fails on them without the separately downloaded toolchain.
enum FlowShaders {
    static let source = common + realm + post + header

    /// The name of the compiled library: it carries the source's fingerprint, so one built from other source is never used.
    static let builtName: String = {
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        return "vhflow-\(digest.prefix(16)).metallib"
    }()

    /// The library compiled ahead of time, if this build carries it. (Not `Bundle.module`: that stops the app when the
    /// bundle isn't there.)
    static func built(for device: any MTLDevice, in folders: [URL] = [Bundle.main.resourceURL, Bundle.main.bundleURL].compactMap { $0 })
        -> (any MTLLibrary)? {
        for folder in folders {
            guard let bundle = Bundle(url: folder.appending(path: "VaulthallaKit_VHFlow.bundle")), let resources = bundle.resourceURL else { continue }
            let file = resources.appending(path: "Shaders/\(builtName)")
            if FileManager.default.fileExists(atPath: file.path), let library = try? device.makeLibrary(URL: file) { return library }
        }
        return nil
    }

    private static let common = #"""
    #include <metal_stdlib>
    using namespace metal;

    constexpr sampler tiled(filter::linear, mip_filter::linear, address::repeat);
    constexpr sampler clamped(filter::linear, mip_filter::linear, address::clamp_to_edge);

    constant float3 CANVAS = float3(0.001821, 0.003347, 0.005605);   // #060B11
    constant float3 CYAN = float3(0.015996, 0.651406, 0.854993);     // #22D3EE
    constant float3 CYAN_LIGHT = float3(0.135633, 0.806952, 0.947307); // #67E8F9

    struct Screen { float4 position [[position]]; float2 uv; };

    vertex Screen fullscreen(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        return { float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv };
    }

    static float3 encodeSRGB(float3 c) {
        float3 a = abs(c);
        return sign(c) * select(1.055 * pow(a, 1.0 / 2.4) - 0.055, a * 12.92, a <= 0.0031308);
    }

    static float luminance(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

    /// The rays of an aurora: broad folds with a fine grain in them, never a hard edge.
    static float combed(texture2d<float> noise, float2 at) {
        float broad = 0;
        for (int i = 0; i < 4; i++) broad += noise.sample(tiled, at + float2((float(i) - 1.5) * 0.022, 0), level(3.0)).b * 0.25;
        float fine = noise.sample(tiled, at * float2(3.1, 1.0), level(2.6)).b;
        return pow(saturate(broad * 0.95 + (fine - 0.5) * 0.42 + 0.06), 2.6);
    }

    // MARK: the noise every surface samples: made once, tileable, four independent fields

    static float hash(uint2 p, uint seed) {
        uint h = p.x * 0x8da6b343u ^ p.y * 0xd8163841u ^ seed * 0xcb1ab31fu;
        h ^= h >> 13; h *= 0x5bd1e995u; h ^= h >> 15; h *= 0x27d4eb2du; h ^= h >> 16;
        return float(h) / 4294967295.0;
    }

    static float gradientNoise(float2 p, uint period, uint seed) {
        uint2 i = uint2(floor(p)); float2 f = fract(p), u = f * f * f * (f * (f * 6 - 15) + 10);
        float corner[4];
        for (uint k = 0; k < 4; k++) {
            uint2 o = uint2(k & 1, k >> 1);
            float a = hash((i + o) % period, seed) * 2 * M_PI_F;
            corner[k] = dot(float2(cos(a), sin(a)), f - float2(o));
        }
        return mix(mix(corner[0], corner[1], u.x), mix(corner[2], corner[3], u.x), u.y);
    }

    kernel void makeNoise(texture2d<float, access::write> out [[texture(0)]], uint2 id [[thread_position_in_grid]]) {
        float2 uv = (float2(id) + 0.5) / float2(out.get_width(), out.get_height());
        float4 sum = 0;
        for (uint field = 0; field < 3; field++) {
            float amplitude = 1, total = 0; uint period = field == 2 ? 8 : 4;
            for (uint octave = 0; octave < 6; octave++) {
                float n = gradientNoise(uv * float(period), period, field * 17 + octave);
                sum[field] += amplitude * (field == 1 ? 1 - 2.6 * abs(n) : n * 1.4);
                total += amplitude; amplitude *= 0.52; period *= 2;
            }
            sum[field] = field == 1 ? sum[field] / total : 0.5 + 0.9 * sum[field] / total * 1.6;
        }
        sum.a = hash(id, 99);
        out.write(saturate(sum), id);
    }
    """#

    private static let realm = #"""

    struct Frame {
        float4x4 matrix;
        float4 right;     // xyz, w: time
        float4 up;        // xyz, w: how much moves in all, 0...1
        float4 size;      // pixels, z: how bright heads and hearts are, w: pixels per point
        float4 lens;      // x: world units to pixels at depth 1, y: how much of the realm is lit, z: aspect, w: how far the middle is
        float4 pointer;   // pixels, z: how much it is there, w: how far its light reaches
        float4 look;      // x: mist, y: how much clearer lines are, z: reflection
    };

    /// 1 under the pointer, 0 away from it.
    static float pointed(constant Frame &frame, float2 pixel) {
        float2 d = (pixel - frame.pointer.xy) / max(frame.pointer.w, 1.0);
        return frame.pointer.z * exp(-dot(d, d));
    }
    struct Node { float4 place, color, params, extra, more; };
    struct Link { float4 p0, p1, p2, p3, color, params, was, pulse, pulseAt, stream; };
    struct Flow { float4 color, params, extra; };

    /// 1 inside, 0 at the view's border.
    static float edges(float2 uv) {
        float2 e = smoothstep(0.0, float2(0.13, 0.17), uv) * smoothstep(0.0, float2(0.13, 0.20), 1 - uv);
        return e.x * e.y;
    }

    // MARK: backdrop (a quarter of the size, upsampled: it holds nothing sharp)

    fragment float4 backdrop(Screen in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]]) {
        float time = frame.right.w, lit = frame.lens.y;
        float2 p = (in.uv - 0.5) * float2(frame.lens.z, 1);
        // Two sheets of mist, the second bent by the first.
        float2 bend = noise.sample(tiled, p * 0.22 + float2(time * 0.0011, 0)).rb - 0.5;
        float low = noise.sample(tiled, p * float2(0.30, 0.52) + bend * 0.22 + float2(-time * 0.0016, 0.13)).r;
        float high = noise.sample(tiled, p * float2(0.62, 1.05) + bend * 0.34 + float2(time * 0.0023, 0.41)).r;
        float mist = smoothstep(0.38, 1.02, low * 0.72 + high * 0.40);
        float bowl = exp(-dot(p * float2(0.95, 1.25), p * float2(0.95, 1.25)) * 2.1);
        float3 deep = float3(0.0015, 0.0095, 0.0165), petrol = float3(0.0030, 0.0250, 0.0400);
        float3 color = mix(deep, petrol, mist) * mist * (0.35 + 0.95 * bowl);
        color += CYAN * 0.0048 * bowl;
        // Aurora: three curtains hung from a wandering line, their rays combed out of the noise.
        for (int i = 0; i < 3; i++) {
            float k = float(i), x = p.x * (0.8 + 0.25 * k) + k * 3.7;
            float fold = noise.sample(tiled, float2(x * 0.16 + time * 0.0028 * (1 + k * 0.5), 0.17 + k * 0.31)).r - 0.5;
            float hem = -0.21 - 0.085 * k + fold * 0.44;
            float rays = combed(noise, float2(x * 0.55 + fold * 0.6 + time * 0.0030, 0.61 + k * 0.13 + p.y * 0.05));
            float above = hem - p.y;
            float curtain = smoothstep(-0.018, 0.035, above) * exp(-max(above, 0.0) * (6.0 + 2.0 * k));
            float3 tone = mix(CYAN, float3(0.05, 0.42, 0.62), saturate(above * 3.4 + 0.2 * k));
            color += tone * curtain * rays * (0.066 - 0.015 * k);
        }
        // The pointer carries a little light through the mist.
        color += CYAN * (0.0035 + 0.030 * mist * mist) * pointed(frame, in.uv * frame.size.xy) * 0.8;
        color *= mix(0.45, 1.0, lit) * frame.look.x;
        // The edges are the page's canvas, so the view has no frame.
        return float4(color * edges(in.uv), 1);
    }

    fragment float4 placeBackdrop(Screen in [[stage_in]], texture2d<float> image [[texture(0)]]) {
        return float4(CANVAS + image.sample(clamped, in.uv).rgb, 1);
    }

    // MARK: the engraved plane

    struct PlaneOut { float4 position [[position]]; float2 plane; };

    vertex PlaneOut planeVertex(uint id [[vertex_id]], constant Frame &frame [[buffer(0)]]) {
        float2 p = (float2(id & 1, id >> 1) * 2 - 1) * float2(6.4, 4.6);
        return { frame.matrix * float4(p.x, -0.34, p.y, 1), p };
    }

    static float hairline(float distance, float width) { return saturate(0.5 + (width * 0.5 - abs(distance)) ); }

    fragment float4 planeFragment(PlaneOut in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]],
                                  texture2d<float> mirror [[texture(1)]]) {
        float2 q = in.plane / float2(1.42, 1);
        float r = length(q), pixel = max(fwidth(r), 1e-4), scale = frame.size.w;
        float angle = atan2(q.y, q.x), ink = 0;
        ink += hairline((r - 1.08) / pixel, scale) * 0.75;
        ink += hairline((r - 1.17) / pixel, scale) * 0.30;
        ink += hairline((r - 2.06) / pixel, scale) * 0.42;
        ink += hairline((r - 2.82) / pixel, scale) * 0.30;
        ink += hairline((r - 2.88) / pixel, scale) * 0.16;
        // Graduations like a navigator's instrument: every three degrees, longer every fifteen.
        float step3 = M_PI_F / 60, near = abs(fract(angle / step3 + 0.5) - 0.5) * step3 * r / pixel;
        float major = step(abs(fract(angle / (step3 * 5) + 0.5) - 0.5), 0.1);
        float tick = saturate(0.5 + scale * 0.5 - near);
        ink += tick * step(1.08, r) * step(r, mix(1.115, 1.17, major)) * 0.55;
        ink += tick * step(mix(2.85, 2.82, major), r) * step(r, 2.88) * 0.35;
        // Eight faint spokes.
        float spoke = abs(fract(angle / (M_PI_F / 4) + 0.5) - 0.5) * (M_PI_F / 4) * r / pixel;
        ink += saturate(0.5 + scale * 0.5 - spoke) * smoothstep(0.42, 0.6, r) * smoothstep(2.82, 2.0, r) * 0.13;
        float veil = noise.sample(tiled, in.plane * 0.09 + frame.right.w * 0.0008).r;
        float fade = smoothstep(4.0, 1.6, r) * (0.35 + 0.9 * veil);
        float3 light = mix(CYAN, float3(0.5, 0.66, 0.75), 0.35) * ink * fade * 0.105 * mix(0.6, 1.0, frame.lens.y);
        light *= frame.look.y * (1 + 2.6 * pointed(frame, in.position.xy));
        // Dark glass: what hangs over it is seen in it, softer and a little unsteady, more so far away.
        if (frame.look.z > 0) {
            float2 uv = in.position.xy / frame.size.xy;
            float2 wave = noise.sample(tiled, in.plane * 0.31 + float2(frame.right.w * 0.004, 0)).rg - 0.5;
            float3 seen = mirror.sample(clamped, uv + wave * float2(0.010, 0.016)).rgb;
            light += seen * frame.look.z * mix(1.15, 0.70, uv.y) * (0.45 + 0.75 * veil) * edges(uv);
        }
        return float4(light, 0);
    }

    // MARK: light under the nodes, lying on the mist

    struct PoolOut { float4 position [[position]]; float2 q; float2 plane; float4 color [[flat]]; };

    vertex PoolOut poolVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                              const device Node *nodes [[buffer(1)]]) {
        Node node = nodes[n];
        float2 q = float2(id & 1, id >> 1) * 2 - 1;
        float reach = node.place.w * 5.6 + 0.35;
        float3 p = float3(node.place.x + q.x * reach * 1.1, -0.36, node.place.z + q.y * reach);
        float light = node.color.w * (0.030 + 0.135 * node.params.z) * node.extra.x * node.more.x * smoothstep(0.35, 0.9, node.extra.w) * (1 - smoothstep(0.0, 0.8, node.more.y));
        return { frame.matrix * float4(p, 1), q, p.xz, float4(node.color.rgb * light, 0) };
    }

    fragment float4 poolFragment(PoolOut in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]]) {
        float fall = saturate(1 - length(in.q));
        float mist = noise.sample(tiled, in.plane * 0.16 + float2(frame.right.w * 0.003, 0)).r;
        fall *= edges(in.position.xy / frame.size.xy);
        return float4(in.color.rgb * fall * fall * smoothstep(0.15, 0.95, mist) * 1.25, 0);
    }

    // MARK: strands and what travels on them

    static float3 bezier(Link l, float s) {
        float u = 1 - s;
        return l.p0.xyz * (u * u * u) + l.p1.xyz * (3 * u * u * s) + l.p2.xyz * (3 * u * s * s) + l.p3.xyz * (s * s * s);
    }

    struct Bent { float4 clip; float2 normal; float pixels; };

    /// How far from the middle a strand that was cut is whole again, 0 to 0.56, for 0 to 1 since it recovered.
    static float mended(float change) { return 0.56 * smoothstep(0.30, 0.95, change); }

    /// The curve at `s` in clip space, the direction across it on screen, and pixels per world unit there.
    static Bent bend(constant Frame &frame, Link l, float s) {
        float4 a = frame.matrix * float4(bezier(l, s), 1), b = frame.matrix * float4(bezier(l, s + 0.004), 1);
        float2 along = (b.xy / b.w - a.xy / a.w) * frame.size.xy;
        along = length(along) > 1e-5 ? normalize(along) : float2(1, 0);
        return { a, float2(-along.y, along.x), frame.lens.x / a.w };
    }

    struct StrandOut { float4 position [[position]]; float across; float s; float half_ [[flat]]; float4 color [[flat]]; float4 params [[flat]]; float4 trim [[flat]]; float4 was [[flat]];
                       float4 pulse [[flat]]; float4 pulseAt [[flat]]; float4 stream [[flat]]; };

    constant uint STRAND_STEPS = 48;

    vertex StrandOut strandVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                                  const device Link *links [[buffer(1)]]) {
        Link l = links[n];
        float s = mix(l.p0.w, l.p3.w, float(id >> 1) / float(STRAND_STEPS)), side = (id & 1) ? 1.0 : -1.0;
        Bent at = bend(frame, l, s);
        float wide = max(at.pixels * (0.035 + 0.075 * l.color.w), 4 * frame.size.w);
        float4 position = at.clip;
        position.xy += at.normal * side * wide * 2 / frame.size.xy * position.w;
        return { position, side * wide, s, wide, l.color, float4(l.params.x, l.p2.w, at.pixels, length(l.p3.xyz - l.p0.xyz)),
                 float4(l.p0.w, l.p3.w, l.params.y, l.params.z), l.was, l.pulse, l.pulseAt, l.stream };
    }

    /// Threads of light in a stream's sheath. They run exactly as far as its particles do, and come round without a seam.
    static float threads(texture2d<float> noise, float t, float phase, float across, float length_, float row) {
        float tiles = max(round(length_ * 1.6), 1.0);
        float2 at = float2((t - phase) * tiles, across * 0.085 + row);
        return smoothstep(0.42, 0.95, noise.sample(tiled, at, level(2.0)).g);
    }

    fragment float4 strandFragment(StrandOut in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]]) {
        int state = int(in.params.x + 0.5);
        float scale = frame.size.w, d = abs(in.across), t = (in.s - in.trim.x) / (in.trim.y - in.trim.x);
        float units = t * in.params.w;       // world units along, near enough
        float core = saturate(0.5 + 0.62 * scale - d), sheath = exp(-pow(d / (in.half_ * 0.42), 2.0));
        float ends = smoothstep(0.0, 0.05, t) * smoothstep(1.0, 0.95, t), line = 0, haze = 0;
        if (state == 0) {               // connected
            line = 0.17 + 0.42 * in.color.w + 0.17 * in.pulseAt.w; haze = 0.018 + 0.16 * in.color.w + 0.030 * in.pulseAt.w;
        } else if (state == 9) {        // only structure
            line = 0.13; haze = 0.008;
        } else if (state == 1) {        // stalled: cut in the middle, bright up to the cut, dashes after it
            float dash = smoothstep(0.42, 0.50, abs(fract(units * 9) - 0.5) * 2);
            line = t < 0.5 ? 0.62 : 0.34 * dash; haze = t < 0.5 ? 0.075 : 0.02;
            float gap = smoothstep(0.075, 0.105, abs(t - 0.5)); line *= gap; haze *= gap;
        } else if (state == 2) {        // failing: in pieces
            float piece = smoothstep(0.30, 0.36, abs(fract(units * 3.2 + 0.25) - 0.5) * 2);
            line = 0.60 * piece; haze = 0.05 * piece;
            float gap = smoothstep(0.075, 0.105, abs(t - 0.5)); line *= gap; haze *= gap;
        } else {                        // down: dots
            float cell = abs(fract(units * 15) - 0.5) * 2;
            line = 0.30 * smoothstep(0.62, 0.74, cell);
        }
        // A change of state: colour and light run out from the middle, where a cut strand grows together.
        float grown = in.trim.z, change = in.trim.w, middle = abs(t - 0.5);
        float3 tone = in.color.rgb;
        if (change < 1) {
            int former = int(in.was.w + 0.5);
            if (state == 0 && former != 0) {
                float gap = former == 3 ? 0.0 : 0.09 * (1 - smoothstep(0.0, 0.38, change));
                float front = mended(change), reached = smoothstep(front + 0.02, front - 0.03, middle);
                float open = gap > 0.001 ? smoothstep(gap - 0.012, gap + 0.012, middle) : 1.0;
                line = mix(former == 3 ? 0.10 : 0.62, line, reached) * open;
                haze = mix(0.05, haze, reached) * open;
                tone = mix(in.was.rgb, tone, reached);
                float flash = exp(-pow((middle - front) / 0.030, 2.0)) * smoothstep(0.26, 0.36, change) * (1 - smoothstep(0.80, 1.0, change));
                line += flash * 1.6; haze += flash * 0.5;
            } else {
                float in_ = smoothstep(0.0, 0.45, change);
                tone = mix(in.was.rgb, tone, in_); line *= mix(0.45, 1.0, in_); haze *= in_;
            }
        }
        // A strand grows from what it hangs on, a light at its tip, and goes back the same way.
        float reach = abs(grown), from = grown < 0 ? 1 - t : t;
        if (reach < 0.999) {
            line = line * smoothstep(reach + 0.004, reach - 0.012, from) + 0.9 * exp(-pow((from - reach) / 0.022, 2.0)) * smoothstep(0.0, 0.1, reach);
            haze = haze * smoothstep(reach + 0.01, reach - 0.03, from) + 0.35 * exp(-pow((from - reach) / 0.030, 2.0)) * smoothstep(0.0, 0.1, reach);
            ends = max(ends, smoothstep(0.0, 0.02, from) * step(from, 0.98));
        }
        float3 light = tone * (core * line * frame.look.y + sheath * haze) * ends;
        float side = in.across / in.half_;
        if (state == 0 && in.stream.z + in.stream.w > 0.002) {
            float there = threads(noise, t, in.stream.x, side, in.params.w, 0.21) * in.stream.z;
            float back = in.stream.w > 0.002 ? threads(noise, 1 - t, in.stream.y, side, in.params.w, 0.67) * in.stream.w : 0.0;
            light += mix(CYAN, CYAN_LIGHT, 0.35) * (there + back) * exp(-pow(side / 0.50, 2.0)) * 0.62 * ends * in.trim.w;
        }
        // Something just happened: one light runs through, its wake behind it.
        if (in.pulse.w > 0) {
            float behind = (in.pulseAt.x - t) * in.pulseAt.y;
            float wake = behind >= 0 ? exp(-behind / in.pulseAt.z * 2.6) : exp(-pow(behind / 0.012, 2.0));
            light += in.pulse.rgb * in.pulse.w * wake * (core * 1.5 + sheath * 0.55) * smoothstep(0.0, 0.01, t) * smoothstep(1.0, 0.99, t);
        }
        return float4(light * in.params.y, 0);
    }

    struct ParticleOut { float4 position [[position]]; float2 q; float3 color [[flat]]; float3 shape [[flat]]; };

    constant uint TAIL_STEPS = 12;

    /// One particle of a flow: a ribbon laid along the curve behind its head, so tails bend with the strand. There is
    /// no particle state to keep: place, tail and brightness follow from the flow's phase and the particle's number.
    vertex ParticleOut particleVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                                      const device Link *links [[buffer(1)]], constant Flow &flow [[buffer(2)]]) {
        Link l = links[uint(flow.extra.x + 0.5)];
        int style = int(flow.params.w + 0.5);
        float k = float(id >> 1) / float(TAIL_STEPS), side = (id & 1) ? 1.0 : -1.0;
        float order = fract(float(n) * 0.6180339887), dice = hash(uint2(n, 7), 3), dice2 = hash(uint2(n, 13), 5);
        float t = fract(order + flow.params.x), presence = saturate(flow.params.y - float(n));
        float reach = length(l.p3.xyz - l.p0.xyz);
        float tail = flow.extra.y * (0.55 + 0.9 * dice) / reach, size = 0.55 + 0.85 * dice2 * dice2 * dice2;
        if (style == 1) { tail = 0.0; size = 1.20; }
        if (style == 2) { size = 0.62; tail *= 0.7; }
        if (style == 3) { t = 0.40 - float(n) * 0.055 / reach; tail = 0; size = 1.15; presence = t > 0.03 ? 1 : 0; }
        // Not all at one speed: some run a little ahead within their slot.
        float head = flow.params.z > 0 ? t : 1 - t, pixels = frame.lens.x / (frame.matrix * float4(bezier(l, 0.5), 1)).w;
        float thick = max(0.0100 * size * pixels, 0.85 * frame.size.w);
        float cap = thick * (style == 1 || style == 3 ? 3.0 : 2.4) / (pixels * reach);   // the glow round the head, in curve units
        float behind = mix(-cap, max(tail, cap), k);
        float s = head - flow.params.z * behind, span = l.p3.w - l.p0.w;
        float place = clamp(l.p0.w + s * span, 0.0, 1.0);
        Bent at = bend(frame, l, place);
        // Across the strand: a loose bundle, or two strands wound round each other.
        float width = 0.012 + 0.040 * flow.color.w, offset;
        if (style == 2) {
            offset = 0.046 * sin(s * reach * 5.2 + (n & 1 ? M_PI_F : 0.0));
        } else if (style == 0) {
            offset = (dice2 - 0.5) * 2 * width + flow.extra.z * (width + 0.016) + 0.006 * sin(s * 9 + dice * 6.28);
        } else { offset = 0; }
        offset *= smoothstep(0.0, 0.16, s) * smoothstep(1.0, 0.84, s);
        float across = side * thick * 3.0;
        float4 position = at.clip;
        position.xy += at.normal * (offset * at.pixels + across) * 2 / frame.size.xy * position.w;
        float ends = smoothstep(0.0, 0.045, t) * smoothstep(1.0, 0.955, t);
        if (style == 3) ends = 1;
        ends *= abs(l.params.y) > 0.999 ? 1.0 : step(l.params.y < 0 ? 1 - head : head, abs(l.params.y));   // only as far as the strand has grown
        // On a strand that was cut, what travels follows the light that mends it.
        if (l.params.x < 0.5 && l.was.w > 0.5 && l.params.z < 1) ends *= smoothstep(mended(l.params.z) + 0.01, mended(l.params.z) - 0.05, abs(head - 0.5));
        float light = presence * ends * l.p2.w * (style == 3 ? 0.9 : (0.80 + 1.0 * flow.color.w) * (0.50 + 0.70 * dice));
        // q.x: along, 0 at the head and 1 at the tail's end, negative ahead of it. q.y: across, in head radii.
        float3 color = mix(flow.color.rgb, float3(1), style == 3 ? 0.0 : 0.04 + 0.10 * dice);
        return { position, float2(behind * reach * pixels / thick, side * 3.0), color * light, float3(tail * reach * pixels / thick, float(style), frame.size.z) };
    }

    fragment float4 particleFragment(ParticleOut in [[stage_in]]) {
        float along = in.q.x, across = in.q.y, r = length(float2(along, across));
        if (in.shape.y == 1.0 || in.shape.y == 3.0) {       // a bead: a bright rim and a soft heart
            float rim = smoothstep(0.45, 0.0, abs(r - 1.05)), heart = exp(-r * r * 1.6);
            return float4(in.color * (rim * 0.95 + heart * 0.8 * in.shape.z + 0.10 * exp(-r * 0.9)), 0);
        }
        float core = exp(-r * r * 1.15) * 1.7 * in.shape.z + 0.10 * exp(-r * 1.15) * smoothstep(3.0, 1.5, r);
        float x = saturate(along / max(in.shape.x, 0.001));
        float trail = along > 0 ? pow(1 - x, 1.7) * exp(-pow(across / mix(0.75, 0.32, x), 2.0)) * 0.78 : 0;
        return float4(in.color * (core + trail), 0);
    }

    // MARK: the stream's fine particles

    struct DustOut { float4 position [[position]]; float size [[point_size]]; float3 color [[flat]]; };

    /// One mote between the comets, at their speed or twice it: wound loosely round the strand in depth, stirred by the same
    /// noise as the mist, and at the end drawn a little way round the rim of the node it reaches. Like the comets it has no
    /// state of its own: everything follows from the flow's phase and its number.
    vertex DustOut dustVertex(uint n [[vertex_id]], constant Frame &frame [[buffer(0)]], const device Link *links [[buffer(1)]],
                              constant Flow &flow [[buffer(2)]], texture2d<float> noise [[texture(0)]]) {
        Link l = links[uint(flow.extra.x + 0.5)];
        float a = hash(uint2(n, 21), 11), b = hash(uint2(n, 34), 17), c = hash(uint2(n, 55), 23), e = hash(uint2(n, 89), 29);
        int style = int(flow.params.w + 0.5);
        bool forward = flow.params.z > 0;
        const float over = 0.10;        // the part of its way spent at the rim
        float way = fract(a + flow.params.x * (b > 0.72 ? 2.0 : 1.0)) * (1 + over), t = min(way, 1.0), past = saturate((way - 1) / over);
        float s = forward ? t : 1 - t, reach = length(l.p3.xyz - l.p0.xyz);
        float3 p = bezier(l, mix(l.p0.w, l.p3.w, s)), q = bezier(l, mix(l.p0.w, l.p3.w, s) + 0.01);
        float3 along = normalize(q - p), side = normalize(cross(along, float3(0, 1, 0))), over_ = cross(side, along);
        float strength = flow.color.w;
        float pinch = 0.22 + 0.78 * smoothstep(0.0, 0.16, s) * smoothstep(1.0, 0.84, s);
        float radius = (style == 2 ? 0.055 : 0.022 + 0.078 * strength) * (0.25 + 0.75 * sqrt(c)) * pinch;
        float turn = e * 2 * M_PI_F + (style == 2 ? s * reach * 5.2 : t * reach * (1.1 + 1.6 * b));
        float2 stir = noise.sample(tiled, float2(s * reach * 0.22, e * 3.0) + frame.right.w * 0.010, level(1.0)).rg - 0.5;
        p += (side * cos(turn) + over_ * sin(turn)) * radius + (side * stir.x + over_ * stir.y) * 0.085 * strength * pinch;
        if (past > 0) {                 // round the rim, and out
            float3 middle = forward ? l.p3.xyz : l.p0.xyz, from = p - middle;
            float x = dot(from, frame.right.xyz), y = dot(from, frame.up.xyz), r = length(float2(x, y)), angle = atan2(y, x);
            angle += (b < 0.5 ? -1 : 1) * past * (1.1 + 1.5 * c);
            r *= mix(1.0, 0.965, past);
            p = middle + (frame.right.xyz * cos(angle) + frame.up.xyz * sin(angle)) * r;
        }
        float4 at = frame.matrix * float4(p, 1);
        float scale = frame.size.w;
        // The pointer parts the stream.
        float2 pixel = (at.xy / at.w * float2(0.5, -0.5) + 0.5) * frame.size.xy, away = pixel - frame.pointer.xy;
        float near = pointed(frame, pixel), close = frame.pointer.z * exp(-dot(away, away) / pow(46 * scale, 2.0));
        float2 shove = away / max(length(away), 1.0) * close * 20 * scale;
        at.xy += shove * float2(2, -2) / frame.size.xy * at.w;
        // Sharp in the middle distance, larger and softer before and behind it.
        float depth = at.w / frame.lens.w - 1, blur = abs(depth) * 9.0;
        float fine = (0.95 + 1.15 * e * e) / (1 + depth), wide = (fine + blur) * scale * 1.35, size = max(wide, 1.6);
        float presence = saturate(flow.extra.w - float(n));
        float ends = smoothstep(0.0, 0.04, t) * (1 - past * past);
        float whole = abs(l.params.y) > 0.999 ? 1.0 : step(l.params.y < 0 ? 1 - s : s, abs(l.params.y));
        if (l.params.x < 0.5 && l.was.w > 0.5 && l.params.z < 1) whole *= smoothstep(mended(l.params.z) + 0.01, mended(l.params.z) - 0.05, abs(s - 0.5));
        float light = presence * ends * whole * l.p2.w * (0.17 + 0.62 * strength) * (0.35 + 0.95 * c) * (1 + 1.3 * near);
        light *= pow(fine / (fine + blur), 1.3) * pow(wide / size, 2.0);
        return { at, size, mix(flow.color.rgb, float3(0.75, 0.95, 1.0), 0.25 * b) * light };
    }

    fragment float4 dustFragment(DustOut in [[stage_in]], float2 q [[point_coord]]) {
        float r = length(q - 0.5) * 2;
        return float4(in.color * smoothstep(1.0, 0.15, r), 0);
    }

    // MARK: nodes

    struct NodeOut { float4 position [[position]]; float2 q; float4 color [[flat]]; float4 params [[flat]]; float4 extra [[flat]]; float4 more [[flat]]; };

    vertex NodeOut nodeVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                              const device Node *nodes [[buffer(1)]]) {
        Node node = nodes[n];
        float2 q = (float2(id & 1, id >> 1) * 2 - 1) * 3.4;
        float3 p = node.place.xyz + (frame.right.xyz * q.x + frame.up.xyz * q.y) * node.place.w;
        // What stands further back is a little fainter, what stands close a little brighter.
        float4 at = frame.matrix * float4(p, 1);
        node.more.x *= clamp(pow(frame.lens.w / at.w, 1.3), 0.74, 1.14);
        return { at, q, node.color, node.params, node.extra, node.more };
    }

    static float diamond(float2 q, float size) { return (abs(q.x) + abs(q.y) - size) * 0.7071; }
    static float hexagon(float2 q, float size) {
        q = abs(q);
        return max(q.x * 0.8660 + q.y * 0.5, q.y) - size;
    }
    static float box(float2 q, float2 half_, float round) {
        float2 d = abs(q) - half_ + round;
        return length(max(d, 0.0)) + min(max(d.x, d.y), 0.0) - round;
    }
    static float triangle(float2 q, float size) {
        q.y += size * 0.12;
        return max(abs(q.x) * 0.8660 + q.y * 0.5, -q.y) - size * 0.5;
    }
    static float cross_(float2 q, float size, float thick) {
        q = float2(q.x + q.y, q.x - q.y) * 0.7071;
        return min(box(q, float2(size, thick), thick), box(q, float2(thick, size), thick));
    }

    fragment float4 nodeFragment(NodeOut in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]]) {
        float2 q = in.q;
        int kind = int(in.params.x + 0.5), state = int(in.params.y + 0.5);
        float aa = max(fwidth(q.x), 1e-4), r = length(q), light = in.color.w, busy = in.params.z, time = frame.right.w;
        float3 tone = in.color.rgb;
        #define FILL(d) saturate(0.5 - (d) / aa)
        #define LINE(d, w) saturate(0.5 + ((w) * 0.5 - abs(d)) / aa)
        float4 out = 0;     // premultiplied; light adds without covering

        if (kind >= 10) {   // a mark on a cut strand
            float disc = FILL(r - 1.0), ring = LINE(r - 0.93, 0.15);
            float glyph = kind == 10 ? max(FILL(box(q - float2(0.24, 0), float2(0.11, 0.40), 0.05)), FILL(box(q + float2(0.24, 0), float2(0.11, 0.40), 0.05)))
                                     : FILL(cross_(q, 0.48, 0.11));
            out = float4(CANVAS * 1.6 * disc, disc);
            out.rgb += tone * (ring * 0.9 + glyph * 1.15 + 0.10 * exp(-max(r - 1, 0.0) * 2.4) * smoothstep(3.3, 1.5, r));
            out.rgb *= in.more.x;
            return out * in.extra.x * (1 - smoothstep(0.0, 0.6, in.more.y));
        }

        // Arriving: the ring draws both ways from where its strand lands, the glass fills, the glyph settles.
        float made = in.extra.w, drawing = smoothstep(0.22, 0.72, made), filled = smoothstep(0.20, 0.55, made), settled = smoothstep(0.52, 0.95, made);
        float release = in.more.y, hover = in.more.w, chosen = in.extra.z;
        #define TIP(a) (2 * abs(fract((a) - in.more.z + 0.5) - 0.5))

        bool offline = state == 4, unknown = state == 5, trouble = state == 2 || state == 3;
        float angle = atan2(q.x, q.y);      // 0 at the top, clockwise
        float turn = angle / (2 * M_PI_F) + 0.5;
        float edge = kind == 3 ? hexagon(q, 0.90) + 0.98 : r;     // buckets are hexagons
        float small = kind >= 2 ? 1.0 : 0.0;
        // Out here there is only its light on the air: most of the pixels, so none of the rest is worked out for them.
        if (r > 2.0 && release <= 0 && chosen <= 0.003) {
            float halo = exp(-(edge - 1.0) * mix(2.4, 1.7, busy)) * smoothstep(3.35, 1.3, r);
            return float4(tone * light * (0.040 + 0.17 * busy + 0.14 * hover) * halo * filled * in.more.x * in.extra.x, 0);
        }

        // Dark glass, lit from its own heart and along the rim.
        float body = FILL(edge - 0.98);
        float nz = sqrt(saturate(1 - edge * edge * 0.98));
        float swirl = noise.sample(tiled, q * 0.13 + float2(in.params.w * 7, time * 0.004 * (1 - float(offline)))).r;
        float3 glass = mix(float3(0.0032, 0.0085, 0.0135), float3(0.0075, 0.0200, 0.0290), saturate(q.y * 0.5 + 0.5));
        glass += tone * light * (0.020 + 0.13 * busy) * nz * smoothstep(0.25, 0.9, swirl) * 1.6;
        glass += tone * (0.05 + 0.30 * light) * pow(1 - nz, 3.0) * 0.55;
        glass += float3(0.55, 0.75, 0.85) * 0.050 * smoothstep(0.32, 0.0, length((q - float2(-0.30, 0.52)) * float2(0.8, 1.7)));
        out = float4(glass * body, body) * filled;

        // The ring: its shape is the state.
        float width = mix(0.050, 0.085, small), whole = 1;
        if (state == 1) width *= 0.7;
        if (offline) whole = smoothstep(0.42, 0.58, abs(fract(turn * (kind < 2 ? 30 : 16)) - 0.5) * 2);
        if (unknown) whole = smoothstep(0.26, 0.34, abs(fract(turn * 8) - 0.5) * 2);
        if (state == 3) whole = smoothstep(0.16, 0.21, abs(fract(turn * 4 + 0.5) - 0.5) * 2);
        float ring = LINE(edge - 0.98, width) * whole;
        if (made < 1) {
            float tip = TIP(turn), drawnTo = drawing * 1.04;
            ring *= smoothstep(drawnTo + 0.004, drawnTo - 0.012, tip);
            out.rgb += CYAN_LIGHT * LINE(edge - 0.98, width * 1.5) * exp(-pow((tip - drawing) / 0.035, 2.0)) * 1.5 * smoothstep(0.0, 0.06, drawing) * (1 - smoothstep(0.90, 1.0, drawing));
        }
        float ringLight = offline ? 0.20 : unknown ? 0.34 : 0.42 + 0.72 * light + 0.9 * busy;
        ringLight += 0.60 * hover;
        out.rgb += tone * ring * ringLight;
        out.a = max(out.a, ring);
        if (kind < 2) {     // a second, engraved ring with graduations, turning so slowly it is felt more than seen
            float outer = kind == 0 ? 1.30 : 1.24, turning = angle + (offline ? 0.0 : time * 0.012);
            float count = kind == 0 ? 72 : 48, each = 2 * M_PI_F / count;
            float near = abs(fract(turning / each + 0.5) - 0.5) * each * r;
            float major = step(abs(fract(turning / (each * 6) + 0.5) - 0.5), 0.084);
            float ticks = saturate(0.5 + (0.011 - near) / aa) * FILL(r - outer) * FILL(mix(outer - 0.07, outer - 0.13, major) - r);
            out.rgb += tone * (LINE(r - outer, 0.016) * 0.30 + ticks * 0.42) * (0.25 + 0.75 * light) * settled;
            if (kind == 0) out.rgb += tone * LINE(r - 1.42, 0.012) * 0.16 * (0.2 + 0.8 * light) * settled;
        }

        // What it is: the gate's keyhole, a server's shelves, a vault's stone, a bucket's bands.
        float glyph = 0, heart = offline ? 0.16 : unknown ? 0.30 : 0.42 + 0.50 * light + 0.75 * busy;
        heart *= settled * mix(1.0, frame.size.z, 0.35 + 0.65 * busy) * (1 + 0.6 * hover);
        heart *= 1 + 2.2 * smoothstep(0.0, 0.18, release);
        float2 outer_ = q;
        q /= mix(1.45, 1.0, settled);       // it comes from a little nearer
        if (kind == 0) {
            float stone = FILL(diamond(q, 0.52)), rim = LINE(diamond(q, 0.68), 0.030);
            float hole = min(length(q - float2(0, 0.085)) - 0.105, max(abs(q.x) - 0.045 - 0.10 * saturate(-q.y), abs(q.y + 0.09) - 0.155));
            glyph = stone * (1 - FILL(hole)) * (0.62 + 0.38 * smoothstep(-0.5, 0.5, q.y)) + rim * 0.8;
        } else if (kind == 1) {
            for (int i = -1; i <= 1; i++) {
                float2 c = q - float2(0, 0.30 * float(i));
                float lamp = FILL(length(c - float2(0.29, 0)) - 0.045);
                glyph += LINE(box(c, float2(0.44, 0.115), 0.05), 0.042) * 0.85 + lamp;
            }
        } else if (kind == 2) {
            glyph = LINE(diamond(q, 0.52), 0.075) * 0.9 + FILL(diamond(q, 0.22)) * 1.1;
        } else {
            glyph = LINE(box(q - float2(0, 0.24), float2(0.42, 0.13), 0.12), 0.075) * 0.9
                  + LINE(length((q - float2(0, -0.02)) * float2(1, 1.7)) - 0.46, 0.08) * FILL(q.y + 0.10) * 0.8
                  + LINE(length((q - float2(0, -0.22)) * float2(1, 1.7)) - 0.46, 0.08) * FILL(q.y + 0.30) * 0.8;
        }
        q = outer_;
        out.rgb += mix(tone, float3(0.72, 0.93, 1.0), offline ? 0.0 : 0.25) * glyph * heart * body;

        // Its light on the air.
        float halo = exp(-max(edge - 1.0, 0.0) * mix(2.4, 1.7, busy)) * smoothstep(3.35, 1.3, r) * (1 - body);
        out.rgb += tone * light * (0.040 + 0.17 * busy + 0.14 * hover) * halo * filled;

        // Back online: one light once round the ring.
        if (in.extra.y < 1) {
            float behind = fract(in.extra.y - (angle / (2 * M_PI_F) + 1));
            out.rgb += CYAN_LIGHT * LINE(r - 0.98, 0.10) * exp(-behind * 9) * 3.0 * (1 - in.extra.y * in.extra.y);
        }

        if (trouble) {      // the badge: a triangle for a warning, a cross for an error
            float size = mix(0.36, 0.62, small);
            float2 b = q - mix(float2(0.80, 0.80), float2(0.92, 0.92), small);
            float cover = FILL(length(b) - size) * settled;
            out.rgb = mix(out.rgb, CANVAS * 1.4, cover);
            out.a = max(out.a, cover);
            float mark;
            if (state == 2) {
                float shape = triangle(b, size * 0.98);
                float bang = min(box(b - float2(0, size * 0.10), float2(size * 0.055, size * 0.17), size * 0.03), length(b + float2(0, size * 0.20)) - size * 0.075);
                mark = FILL(shape) * (1 - FILL(bang));
            } else {
                mark = FILL(length(b) - size * 0.80) * (1 - FILL(cross_(b, size * 0.40, size * 0.10)));
            }
            out.rgb += tone * mark * 0.95 * settled;
        }
        // Leaving: a last glow, then its light opens outward and is gone.
        if (release > 0) {
            float wide = 0.98 + 1.55 * (1 - pow(1 - release, 2.0));
            out *= 1 - smoothstep(0.12, 0.70, release);
            out.rgb += tone * (0.35 + 0.65 * light) * LINE(r - wide, 0.05) * pow(1 - release, 1.6) * 1.1;
        }
        out.rgb *= in.more.x;
        // Selected: a clear ring of its own, open at the diagonals, closing in on the node.
        if (chosen > 0.003) {
            float at = (kind == 0 ? 1.60 : kind == 1 ? 1.44 : 1.44) * mix(1.22, 1.0, chosen);
            float open = smoothstep(0.060, 0.075, abs(fract(turn * 4) - 0.5));
            out.rgb += CYAN_LIGHT * LINE(r - at, small > 0.5 ? 0.075 : 0.036) * open * chosen * 1.05;
            out.rgb += CYAN_LIGHT * exp(-abs(r - at) * (small > 0.5 ? 7.0 : 11.0)) * open * chosen * 0.10;
        }
        return out * in.extra.x;
    }

    // MARK: what just happened

    struct Moment { float4 place, color, params, extra, mark; };
    struct MomentOut { float4 position [[position]]; float2 q; float4 color [[flat]]; float4 params [[flat]]; float4 extra [[flat]]; float4 mark [[flat]]; };

    vertex MomentOut momentVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                                  const device Moment *moments [[buffer(1)]]) {
        Moment m = moments[n];
        float2 q = (float2(id & 1, id >> 1) * 2 - 1) * 4.4;
        float3 p = m.place.xyz + (frame.right.xyz * q.x + frame.up.xyz * q.y) * m.place.w;
        return { frame.matrix * float4(p, 1), q, m.color, m.params, m.extra, m.mark };
    }

    static float stroke(float2 p, float2 a, float2 b, float drawn) {
        float2 d = b - a; float h = clamp(dot(p - a, d) / dot(d, d), 0.0, max(drawn, 0.001));
        return length(p - a - d * h);
    }

    fragment float4 momentFragment(MomentOut in [[stage_in]]) {
        float2 q = in.q;
        float aa = max(fwidth(q.x), 1e-4), r = length(q), open = in.params.z, bright = in.color.w;
        float3 tone = in.color.rgb;
        int mark = int(in.params.x + 0.5), shape = int(in.params.y + 0.5);
        float4 out = 0;
        if (in.mark.w > 0.5) {      // the light under way
            // The arrowhead cuts into the stream it runs on, so it is seen on the brightest one too.
            if (mark == 1) out.a = smoothstep(1.9, 0.9, r) * 0.78 * bright;
            float heart = mark == 1 ? 0.35 : 1.5;       // behind an arrowhead it stays low, so the head is seen
            out.rgb += (mix(tone, float3(1), 0.25) * exp(-r * r * 2.6) * heart + tone * 0.15 * exp(-r * 1.3) * smoothstep(4.2, 1.5, r)) * bright;
        }
        if (open >= 0) {            // the ring, once
            float at = mix(1.06, 3.5, open), turn = atan2(q.x, q.y) / (2 * M_PI_F) + 0.5, d = r - at, whole = 1;
            if (shape == 1) d = triangle(q, at * 1.18);
            if (shape == 2) whole = smoothstep(0.16, 0.21, abs(fract(turn * 4 + 0.5) - 0.5) * 2);
            if (shape == 3) whole = smoothstep(0.42, 0.58, abs(fract(turn * 22) - 0.5) * 2);
            if (shape == 4) whole = smoothstep(0.26, 0.32, abs(q.x) / max(r, 1e-3));
            float fade = pow(1 - open, 1.25) * bright * smoothstep(4.3, 3.6, r);
            out.rgb += tone * (LINE(d, mix(0.20, 0.055, open)) * 1.7 + exp(-abs(d) * 5.5) * 0.34) * whole * fade;
            out.rgb += tone * exp(-r * r * 0.9) * pow(1 - open, 5.0) * 0.85 * bright;
        }
        if (mark > 0 && in.params.w > 0) {
            float2 p = (q - in.mark.xy) / in.mark.z;
            float wide = aa / in.mark.z, there = in.params.w;
            #define INK(d) saturate(0.5 - (d) / wide)
            float drawn = in.extra.z, glyph = 0, disc = 0, rim = 0, rp = length(p);
            if (in.mark.w < 0.5) {
                disc = INK(rp - 1.0) * there;
                rim = INK(abs(rp - 0.93) - 0.065);
            }
            if (mark == 1) {        // an arrowhead, the way it goes
                float2 x = float2(cos(in.extra.y), sin(in.extra.y)), v = float2(dot(p, x), dot(p, float2(-x.y, x.x)));
                float big = in.mark.w > 0.5 ? 1.0 : 0.62;
                glyph = INK(min(stroke(v, float2(0.55, 0) * big, float2(-0.30, 0.78) * big, 1), stroke(v, float2(0.55, 0) * big, float2(-0.30, -0.78) * big, 1)) - 0.15 * big);
            } else if (mark == 2) { // a check that draws itself
                float first = stroke(p, float2(-0.44, 0.00), float2(-0.13, -0.34), saturate(drawn * 3));
                float second = drawn > 0.33 ? stroke(p, float2(-0.13, -0.34), float2(0.46, 0.36), saturate(drawn * 1.5 - 0.5)) : 9.0;
                glyph = INK(min(first, second) - 0.105);
            } else if (mark == 3) {
                glyph = INK(cross_(p, 0.50 * smoothstep(0.0, 0.6, drawn), 0.11));
            } else if (mark == 4) {
                glyph = max(INK(box(p - float2(0.24, 0), float2(0.11, 0.40), 0.05)), INK(box(p + float2(0.24, 0), float2(0.11, 0.40), 0.05)));
            } else if (mark == 5) { // a triangle with its bang; its own outline instead of the disc's
                disc = INK(triangle(p, 1.55)) * there; rim = INK(abs(triangle(p, 1.50)) - 0.06);
                glyph = INK(min(box(p - float2(0, 0.02), float2(0.085, 0.27), 0.05), length(p + float2(0, 0.44)) - 0.11));
            } else if (mark == 6) { // not reachable
                glyph = INK(stroke(p, float2(-0.62, -0.62), float2(0.62, 0.62), drawn) - 0.085);
            } else {                // there again
                glyph = INK(rp - 0.34);
            }
            out.rgb = mix(out.rgb, CANVAS * 1.6, disc);
            out.a = max(out.a, disc);
            out.rgb += tone * (rim * 0.95 + glyph * 1.25) * there * (in.mark.w > 0.5 ? bright * 1.5 : 1.0);
            out.rgb += tone * exp(-max(rp - 1, 0.0) * 2.6) * smoothstep(3.0, 1.2, rp) * 0.12 * there * step(in.mark.w, 0.5);
        }
        return out * in.extra.x;
    }

    /// Its light running out over the floor.
    struct RippleOut { float4 position [[position]]; float2 q; float2 plane; float4 color [[flat]]; float open [[flat]]; };

    vertex RippleOut rippleVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                                  const device Moment *moments [[buffer(1)]]) {
        Moment m = moments[n];
        float2 q = float2(id & 1, id >> 1) * 2 - 1;
        float reach = m.place.w * 4.5 + 0.9;
        float3 p = float3(m.place.x + q.x * reach * 1.15, -0.34, m.place.z + q.y * reach);
        float light = m.extra.w < 0 ? 0.0 : m.color.w * m.extra.x * frame.look.x;
        return { frame.matrix * float4(p, 1), q, p.xz, float4(m.color.rgb * light, 0), m.extra.w };
    }

    fragment float4 rippleFragment(RippleOut in [[stage_in]], constant Frame &frame [[buffer(0)]], texture2d<float> noise [[texture(0)]]) {
        float r = length(in.q), mist = noise.sample(tiled, in.plane * 0.20).r, at = in.open * 0.94;
        float wave = exp(-pow((r - at) / (0.035 + 0.07 * in.open), 2.0)) + 0.35 * smoothstep(at, at * 0.3, r);
        return float4(in.color.rgb * wave * pow(1 - in.open, 1.4) * (0.15 + 0.9 * mist) * 0.42 * smoothstep(1.0, 0.85, r) * edges(in.position.xy / frame.size.xy), 0);
    }

    // MARK: words

    struct Glyph { float4 place; float4 box; float4 uv; float4 color; };   // box: from the place on screen, in pixels
    struct GlyphOut { float4 position [[position]]; float2 uv; float4 color [[flat]]; };

    vertex GlyphOut labelVertex(uint id [[vertex_id]], uint n [[instance_id]], constant Frame &frame [[buffer(0)]],
                                const device Glyph *glyphs [[buffer(1)]]) {
        Glyph g = glyphs[n];
        float2 corner = float2(id & 1, id >> 1);
        float4 at = frame.matrix * float4(g.place.xyz, 1);
        float2 anchor = (at.xy / at.w * float2(0.5, -0.5) + 0.5) * frame.size.xy;
        // Whole pixels, so text stays sharp while the camera drifts.
        float2 pixel = round(anchor + g.box.xy) + corner * g.box.zw;
        float2 clip = (pixel / frame.size.xy * 2 - 1) * float2(1, -1);
        return { float4(clip, 0, 1), mix(g.uv.xy, g.uv.zw, corner), g.color };
    }

    fragment float4 labelFragment(GlyphOut in [[stage_in]], texture2d<float> atlas [[texture(0)]]) {
        float ink = atlas.sample(clamped, in.uv, level(0)).r;
        float shade = saturate(atlas.sample(clamped, in.uv, level(3)).r * 2.6 + atlas.sample(clamped, in.uv, level(2)).r * 0.6) * 0.86;
        float a = ink * in.color.a;
        return float4(in.color.rgb * a, max(a, shade * in.color.a));
    }
    """#

    private static let post = #"""

    // MARK: light that spills over, and the way to the screen

    /// Quarter size, only what is bright: four taps weighted against single hot pixels, so nothing flickers.
    fragment float4 bright(Screen in [[stage_in]], texture2d<float> scene [[texture(0)]]) {
        float2 texel = 1 / float2(scene.get_width(), scene.get_height());
        float3 sum = 0; float weight = 0;
        for (int i = 0; i < 4; i++) {
            float3 c = scene.sample(clamped, in.uv + (float2(i & 1, i >> 1) * 2 - 1) * texel).rgb;
            float peak = max3(c.r, c.g, c.b), knee = clamp(peak - 0.08, 0.0, 0.30), keep = max(knee * knee / 0.6, peak - 0.26) / max(peak, 1e-4);
            float w = 1 / (1 + peak);
            sum += c * keep * w; weight += w;
        }
        return float4(sum / weight, 1);
    }

    struct Finish { float4 bloom; float4 range; };    // bloom weights; x: headroom above white, y: time, z: aspect, w: light in the mist

    fragment float4 finish(Screen in [[stage_in]], constant Finish &f [[buffer(0)]], texture2d<float> scene [[texture(0)]],
                           texture2d<float> near [[texture(1)]], texture2d<float> middle [[texture(2)]],
                           texture2d<float> far [[texture(3)]], texture2d<float> noise [[texture(4)]], texture2d<float> wide [[texture(5)]]) {
        float3 c = scene.sample(clamped, in.uv).rgb;
        float3 around = wide.sample(clamped, in.uv).rgb;
        c += near.sample(clamped, in.uv).rgb * f.bloom.x + middle.sample(clamped, in.uv).rgb * f.bloom.y + far.sample(clamped, in.uv).rgb * f.bloom.z
            + around * f.bloom.w;
        // What is bright lights the mist it stands in.
        if (f.range.w > 0) {
            float2 p = in.uv * float2(f.range.z, 1);
            float mist = smoothstep(0.36, 0.86, noise.sample(tiled, p * float2(0.55, 0.9) + float2(f.range.y * 0.0021, 0.3)).r);
            c += around * mist * f.range.w;
        }
        // Straight through up to a knee (the canvas and the text keep their exact colours), then a shoulder to the
        // display's peak that keeps the hue and lets only the hottest cores go white.
        float peak = max3(c.r, c.g, c.b), knee = 0.55, top = f.range.x;
        if (peak > knee) {
            float shown = knee + (top - knee) * (1 - exp(-(peak - knee) / (top - knee)));
            c = mix(c * (shown / peak), float3(shown), saturate((peak - 1.4) * 0.16) * 0.8);
        }
        float grain = noise.sample(tiled, in.position.xy / 512, level(0)).a - 0.5;
        return float4(encodeSRGB(c) + grain / 255, 1);
    }
    """#

    private static let header = #"""

    struct Header {
        float4 size;     // pixels, z: time, w: pixels per point
        float4 tint;     // rgb, w: how much shows (0 while the art fades in)
        float4 mood;     // x: life 0...1 (offline is 0), y: activity, z: alarm 0...1, w: has art
        float4 alarm;    // the colour of the alarm, w: breath
        float4 art;      // art width over height, focus x and y in the art, w: scroll 0...1
        float4 falls;    // the rectangle of falling water in the art: x0, y0, x1, y1
        float4 words;    // where text stands: x0, y0, x1, y1 of the view
        float4 limit;    // x: the most light under it, y: how far the light is round the ring (-1: none), z: the ring's radius in the art
    };

    static float3 curtains(float2 p, float time, float3 tint, texture2d<float> noise, float hang) {
        float3 sum = 0;
        for (int i = 0; i < 3; i++) {
            float k = float(i), x = p.x * (0.55 + 0.2 * k) + k * 2.3;
            float fold = noise.sample(tiled, float2(x * 0.20 + time * 0.0040 * (1 + 0.4 * k), 0.23 + k * 0.29)).r - 0.5;
            float hem = hang - 0.10 * k + fold * 0.75, above = hem - p.y;
            float rays = combed(noise, float2(x * 0.42 + fold * 0.6 - time * 0.0035, 0.53 + k * 0.17 + p.y * 0.03));
            float veil = smoothstep(-0.03, 0.06, above) * exp(-max(above, 0.0) * (3.6 + k));
            sum += mix(tint, tint * float3(0.35, 0.55, 0.85), saturate(above * 2.2)) * veil * rays * (1 - 0.25 * k) * 1.9;
        }
        return sum;
    }

    /// The gate drawn from nothing, for when no art is given: ridges in mist, and a ring of light above them.
    static float3 drawnRealm(float2 uv, float2 p, float aspect, float2 focus, constant Header &h, texture2d<float> noise, float pixel) {
        float3 sky = mix(float3(0.0040, 0.0190, 0.0300), float3(0.0100, 0.0560, 0.0800), smoothstep(0.1, 0.8, uv.y)) * (0.25 + 0.75 * smoothstep(0.0, 0.9, uv.x));
        float2 q = p - focus * float2(aspect, 1);
        float r = length(q);
        float3 c = sky + h.tint.rgb * 0.13 * exp(-r * 3.6) * h.mood.x;
        float ring = saturate(0.5 + (0.0045 - abs(r - 0.27)) / pixel) + 0.35 * saturate(0.5 + (0.0012 - abs(r - 0.315)) / pixel);
        float each = 2 * M_PI_F / 72, near = abs(fract(atan2(q.x, q.y) / each + 0.5) - 0.5) * each * r;
        ring += 0.45 * saturate(0.5 + (0.0011 - near) / pixel) * step(0.290, r) * step(r, 0.312);
        float stone = (abs(q.x) + abs(q.y) - 0.085) * 0.7071;
        float hole = min(length(q + float2(0, 0.014)) - 0.017, max(abs(q.x) - 0.0075 - 0.10 * max(q.y, 0.0), abs(q.y - 0.017) - 0.026));
        ring += saturate(0.5 - stone / pixel) * saturate(0.5 + hole / pixel) * 0.9 + 0.5 * saturate(0.5 + (0.0018 - abs(stone - 0.016)) / pixel);
        c += h.tint.rgb * ring * mix(0.10, 0.75 + 0.35 * h.alarm.w, h.mood.x) + h.tint.rgb * 0.16 * exp(-abs(r - 0.27) * 24) * h.mood.x;
        for (int i = 0; i < 3; i++) {
            float k = float(i);
            float line = 0.66 + 0.115 * k - 0.40 * (noise.sample(tiled, float2(uv.x * (0.42 + 0.22 * k) + 0.37 * k + 0.11, 0.21 + 0.27 * k)).g - 0.45) * (0.45 + 0.75 * uv.x);
            float land = smoothstep(line - pixel, line + pixel, uv.y);
            float3 stone3 = mix(float3(0.0060, 0.0300, 0.0430), float3(0.0018, 0.0060, 0.0095), k / 2);
            c = mix(c, stone3 + h.tint.rgb * 0.030 * h.mood.x * exp(-(uv.y - line) * 26) * exp(-abs(q.x) * 1.4), land);
        }
        return c;
    }

    fragment float4 headerArt(Screen in [[stage_in]], constant Header &h [[buffer(0)]], texture2d<float> art [[texture(0)]],
                              texture2d<float> noise [[texture(1)]]) {
        float2 uv = in.uv;
        float aspect = h.size.x / h.size.y, time = h.size.z, life = h.mood.x, busy = h.mood.y, breath = h.alarm.w;
        float2 p = float2(uv.x * aspect, uv.y);
        float2 focus = h.art.yz;       // where the light comes from, in the view
        float3 color, glow; float water = 0, returning = 0;

        if (h.mood.w > 0.5) {
            // Cover the view, keep the focal point in it, and drift by a hundredth over a minute.
            float zoom = 1.035 + 0.010 * sin(time * 2 * M_PI_F / 71);
            float2 fit = aspect > h.art.x ? float2(1, h.art.x / aspect) : float2(aspect / h.art.x, 1);
            float2 slack = 1 - fit / zoom, a = slack * saturate((h.art.yz - 0.5 * fit) / max(1 - fit, 1e-3));
            a.x = fit.x > 0.999 ? slack.x * (0.75 + 0.2 * sin(time * 2 * M_PI_F / 83)) : a.x;
            a.y = clamp(a.y + h.art.w * 0.10, 0.0, max(slack.y, 0.0));
            float2 at = a + uv * fit / zoom;
            focus = (h.art.yz - a) * zoom / fit;
            color = art.sample(clamped, at).rgb;
            glow = art.sample(clamped, at, level(5.0)).rgb;
            if (h.limit.y >= 0 && h.limit.z > 0) {
                // The node is back: one light round the ring from the top, its tail behind it, gone as it arrives.
                float2 q = (at - h.art.yz) * float2(h.art.x, 1);
                float behind = smoothstep(0.0, 1.0, h.limit.y) * 1.08 - fract(atan2(q.x, -q.y) / (2 * M_PI_F) + 1);
                float off = abs(length(q) - h.limit.z);
                returning = smoothstep(-0.035, 0.0, behind) * exp(-max(behind, 0.0) * 4.5) * (exp(-off * off * 16000) + 0.16 * exp(-off * 60)) * smoothstep(1.0, 0.75, h.limit.y);
            }
            float2 box = smoothstep(h.falls.xy, h.falls.xy + 0.05, at) * smoothstep(h.falls.zw, h.falls.zw - 0.05, at);
            water = box.x * box.y;

            // Everything blue in the plate turns towards the node's own light; the gold and the lit windows stay.
            float blue = smoothstep(0.0, 0.03, color.b - color.r), warm = smoothstep(0.01, 0.10, color.r - color.b);
            // (By how blue each pixel is, so the moon stays white; the product's own cyan leaves the plate as painted.)
            float3 turned = h.tint.rgb / luminance(h.tint.rgb);
            float strength = saturate(length(h.tint.rgb - CYAN) * 5) * 0.80;
            float vivid = saturate((color.b - color.r) / max(color.b, 1e-4)), vividGlow = saturate((glow.b - glow.r) / max(glow.b, 1e-4));
            color = mix(color, luminance(color) * mix(float3(1), turned, vivid), blue * strength);
            glow = mix(glow, luminance(glow) * mix(float3(1), turned, vividGlow), strength);
            // The gate breathes, falling water glints, windows flicker like fires.
            float lamp = smoothstep(0.10, 0.45, color.b - color.r * 1.2) * smoothstep(0.18, 0.55, luminance(color));
            color *= 1 + lamp * life * (0.40 * breath + 1.1 * busy);
            color *= mix(1.0, 0.25, lamp * (1 - life));
            float glint = noise.sample(tiled, float2(at.x * 5.2, at.y * 0.55 - time * 0.022)).b;
            color *= 1 + water * smoothstep(0.02, 0.22, luminance(color)) * (glint - 0.5) * 1.5 * life;
            float fire = noise.sample(tiled, floor(at * float2(260, 90)) * 0.0137 + time * 0.012, level(0)).r;
            color *= mix(1.0, mix(0.35, 0.72 + 0.62 * fire, life), warm);
        } else {
            float pixel = 1 / h.size.y;
            color = drawnRealm(uv, p, aspect, focus, h, noise, pixel);
            glow = color * 0.35 + h.tint.rgb * 0.10 * exp(-length(p - focus * float2(aspect, 1)) * 2.4) * life;
        }

        float2 from = p - focus * float2(aspect, 1);
        float reach = length(from);

        // Aurora, only where the picture is dark sky.
        float sky = smoothstep(0.050, 0.004, luminance(glow) + luminance(color) * 0.5) * smoothstep(0.80, 0.30, uv.y);
        if (h.mood.w > 0.5) sky *= smoothstep(0.55, 1.25, reach);
        color += curtains(p, time, h.tint.rgb, noise, 0.46) * sky * (0.105 + 0.12 * busy) * life;

        // Slow shafts of light from the gate, seen only where there is mist to catch them.
        float around = atan2(from.y, from.x) / (2 * M_PI_F);
        float shafts = noise.sample(tiled, float2(around * 3.0, 0.37 + time * 0.0030)).b * noise.sample(tiled, float2(around * 2.0 + 0.4, 0.71 - time * 0.0022)).b;
        float2 bend = noise.sample(tiled, p * 0.21 + float2(time * 0.0022, 0)).rb - 0.5;
        float thin = noise.sample(tiled, p * float2(0.26, 0.55) + bend * 0.24 + float2(-time * 0.0052, 0.1)).r;
        float thick = noise.sample(tiled, p * float2(0.47, 0.95) + bend * 0.36 + float2(-time * 0.0086, 0.6)).r;
        float mist = smoothstep(0.40, 0.95, thin * 0.6 + thick * 0.5) * mix(0.30, 1.0, smoothstep(0.15, 0.95, uv.y));
        color += h.tint.rgb * pow(saturate(shafts * 2.0), 2.0) * smoothstep(0.02, 0.35, reach) * exp(-reach * 1.35) * (0.12 + 0.20 * busy) * (0.35 + 0.65 * mist) * life;
        float3 lit = glow * 1.15 + h.tint.rgb * (0.006 + 0.020 * exp(-reach * 1.6) * (0.6 + 0.4 * breath) * life);
        color = mix(color, lit, mist * 0.50);

        // What is wrong shows as light from below the horizon, and the gate's own light sinks.
        float low = smoothstep(0.35, 1.0, uv.y) * (0.35 + 0.65 * mist) * smoothstep(0.30, 0.85, uv.x);
        color = mix(color, color * 0.72, h.mood.z * 0.8) + h.alarm.rgb * low * 0.19 * h.mood.z;

        // Offline: the colour and the light leave together.
        color = mix(float3(luminance(color)) * float3(0.62, 0.98, 1.40) * 0.42, color, life);
        color += mix(h.tint.rgb, float3(1), 0.25) * returning * 1.3;

        // Room for the title on the left, and an edge that is the page itself.
        color *= mix(0.22, 1.0, smoothstep(0.20, 0.62, uv.x));
        float page = smoothstep(1.0, 0.56, uv.y) * h.tint.w;
        color = CANVAS + max(color - CANVAS, 0.0) * page;
        float peak = max3(color.r, color.g, color.b);
        if (peak > 0.6) color *= (0.6 + 0.4 * (1 - exp(-(peak - 0.6) / 0.4))) / peak;
        // Under words the light has a ceiling, so text reads whatever the plate shows there; what is darker keeps its detail.
        float2 inside = smoothstep(h.words.xy - float2(0.05, 0.08), h.words.xy, uv) * smoothstep(h.words.zw + float2(0.05, 0.08), h.words.zw, uv);
        float light = luminance(color), under = h.limit.x * 0.55, rest = h.limit.x - under;
        if (light > under) color *= mix(1.0, (under + rest * (1 - exp(-(light - under) / rest))) / light, inside.x * inside.y);
        float grain = noise.sample(tiled, in.position.xy / 512, level(0)).a - 0.5;
        return float4(encodeSRGB(color) + grain / 255, 1);
    }
    """#
}
