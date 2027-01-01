#if os(iOS)
/// Compiled on the device when the screen opens for the first time, on a background thread, so building the app needs no separate Metal toolchain.
/// Drawing order: camera image, window cut (stencil), scanned surfaces, room tint, lines, subjects, window rim.
let xrayShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Uniforms {
    float4x4 viewProjection;
    float4 eye;
    float4 plane;          // n.p + d, positive behind the wall
    float4 imageMatrix;    // view uv -> camera image uv, 2x2 column major
    float2 imageOffset;
    float2 viewport;       // pixels
    float2 fade;           // metres behind the wall: full strength, weakest
    float lineWidth;       // pixels at one metre
    float hasDepth;
};

// MARK: camera image

struct ImageVertex { float4 position [[position]]; float2 uv; };

vertex ImageVertex imageVertex(uint id [[vertex_id]], constant Uniforms &u [[buffer(1)]]) {
    float2 p = float2(id & 1, id >> 1);
    ImageVertex o;
    o.position = float4(p.x * 2 - 1, 1 - p.y * 2, 1, 1);
    o.uv = float2x2(u.imageMatrix.xy, u.imageMatrix.zw) * p + u.imageOffset;
    return o;
}
fragment float4 imageFragment(ImageVertex in [[stage_in]], texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = luma.sample(s, in.uv).r;
    float2 c = chroma.sample(s, in.uv).rg - 0.5;
    // Full range BT.601, the format of ARFrame.capturedImage.
    return float4(y + 1.402 * c.y, y - 0.344 * c.x - 0.714 * c.y, y + 1.772 * c.x, 1);
}

// MARK: window

struct WindowInfo { float4 centre; float4 right; float4 half_; float4 colour; };
struct WindowVertex { float4 position [[position]]; float2 local; float depth; };

vertex WindowVertex windowVertex(uint id [[vertex_id]], constant Uniforms &u [[buffer(1)]], constant WindowInfo &w [[buffer(2)]]) {
    float2 s = float2(id & 1, id >> 1) * 2 - 1;
    float2 half_ = w.half_.xy + 0.01;
    WindowVertex o;
    o.local = s * half_;
    o.position = u.viewProjection * float4(w.centre.xyz + w.right.xyz * o.local.x + float3(0, o.local.y, 0), 1);
    o.depth = o.position.w;
    return o;
}
static float windowEdge(float2 p, float2 half_) {
    float r = min(0.05, min(half_.x, half_.y));
    float2 q = abs(p) - half_ + r;
    return length(max(q, 0)) + min(max(q.x, q.y), 0.0) - r;
}
/// True where the LiDAR sees something clearly in front of the wall: that must not be cut away.
static bool occluded(float4 position, float depth, constant Uniforms &u, depth2d<float> live) {
    if (u.hasDepth < 0.5) return false;
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    float2 uv = float2x2(u.imageMatrix.xy, u.imageMatrix.zw) * (position.xy / u.viewport) + u.imageOffset;
    float d = live.sample(s, uv);
    return d > 0.1 && d < depth - max(0.25, depth * 0.08);
}
fragment float4 windowCut(WindowVertex in [[stage_in]], constant Uniforms &u [[buffer(1)]], constant WindowInfo &w [[buffer(2)]],
                          depth2d<float> live [[texture(0)]]) {
    if (windowEdge(in.local, w.half_.xy) > 0) discard_fragment();
    if (occluded(in.position, in.depth, u, live)) discard_fragment();
    return float4(w.colour.rgb, 0.96);
}
fragment float4 windowRim(WindowVertex in [[stage_in]], constant Uniforms &u [[buffer(1)]], constant WindowInfo &w [[buffer(2)]],
                          depth2d<float> live [[texture(0)]]) {
    float e = windowEdge(in.local, w.half_.xy), px = max(fwidth(e), 1e-5);
    float a = 1 - smoothstep(1.0, 2.0, abs(e) / px);
    if (a <= 0 || occluded(in.position, in.depth, u, live)) discard_fragment();
    return float4(0.925, 0.93, 0.91, 0.75 * a);
}

// MARK: scanned surfaces

struct SurfaceVertex { float4 position [[position]]; float clip [[clip_distance]] [1]; float3 world; float behind; };
struct SurfaceFragment { float4 position [[position]]; float3 world; float behind; };

vertex SurfaceVertex surfaceVertex(uint id [[vertex_id]], const device packed_float3 *v [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    float3 p = v[id];
    SurfaceVertex o;
    o.position = u.viewProjection * float4(p, 1);
    o.behind = dot(u.plane, float4(p, 1));
    o.clip[0] = o.behind - 0.04;
    o.world = p;
    return o;
}
fragment float4 surfaceFragment(SurfaceFragment in [[stage_in]], constant Uniforms &u [[buffer(1)]]) {
    float3 n = normalize(cross(dfdx(in.world), dfdy(in.world)));
    // Level surfaces get one flat tone: shading them would only show the sensor noise.
    float facing = abs(n.y) > 0.7 ? 0.35 : 0.35 + 0.65 * abs(dot(n, normalize(u.eye.xyz - in.world)));
    float near_ = 1 - smoothstep(u.fade.x, u.fade.y, in.behind);
    float3 ink = float3(0.055, 0.067, 0.075);
    return float4(ink + float3(0.105, 0.125, 0.135) * facing * near_, 1);
}

// Mesh collected so far, drawn over the camera while scanning.
struct WireVertex { float4 position [[position]]; float alpha; };
vertex WireVertex wireVertex(uint id [[vertex_id]], const device packed_float3 *v [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    float3 p = v[id];
    WireVertex o;
    o.position = u.viewProjection * float4(p, 1);
    o.alpha = 0.55 * (1 - smoothstep(1.0, 4.5, distance(p, u.eye.xyz)));
    return o;
}
fragment float4 wireFragment(WireVertex in [[stage_in]]) { return float4(0.42, 0.76, 0.69, in.alpha); }

// MARK: flat colour (room tint, silhouettes)

struct FlatVertex { float4 position [[position]]; float clip [[clip_distance]] [1]; };
struct FlatFragment { float4 position [[position]]; };
vertex FlatVertex flatVertex(uint id [[vertex_id]], const device packed_float3 *v [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    float3 p = v[id];
    FlatVertex o;
    o.position = u.viewProjection * float4(p, 1);
    // Room polygons follow 10 cm cells and may reach into the wall.
    o.clip[0] = dot(u.plane, float4(p, 1)) - 0.12;
    return o;
}
fragment float4 flatFragment(FlatFragment in [[stage_in]], constant float4 &colour [[buffer(2)]]) { return colour; }

// MARK: lines

struct Line { float4 a; float4 b; float4 n; };   // a.w class, b.w alpha
struct LineVertex { float4 position [[position]]; float clip [[clip_distance]] [1]; float4 colour; float across; float width; };
struct LineFragment { float4 position [[position]]; float4 colour; float across; float width; };

static float3 lineColour(int c) {
    switch (c) {
        case 2: return float3(0.30, 0.34, 0.35);                    // floor grid
        case 1: case 6: case 7: return float3(0.80, 0.82, 0.80);    // wall, window, door
        case 20: return float3(1.0, 0.64, 0.25);                    // live subject
        default: return float3(0.42, 0.76, 0.69);                   // furniture and the rest
    }
}
vertex LineVertex lineVertex(uint id [[vertex_id]], uint i [[instance_id]], const device Line *lines [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    Line l = lines[i];
    LineVertex o;
    float3 mid = (l.a.xyz + l.b.xyz) * 0.5;
    bool level = abs(l.n.y) > 0.7;
    // Surfaces that face away belong to the far side of a wall.
    bool away = dot(l.n.xyz, l.n.xyz) > 0.5 && dot(l.n.xyz, u.eye.xyz - mid) <= 0;
    float4 a = u.viewProjection * float4(l.a.xyz, 1), b = u.viewProjection * float4(l.b.xyz, 1);
    const float nearW = 0.05;
    if (away || (a.w < nearW && b.w < nearW)) {
        o.position = float4(0, 0, -1, 1); o.clip[0] = -1; o.colour = 0; o.across = 0; o.width = 1;
        return o;
    }
    float ta = 0, tb = 1;
    if (a.w < nearW) ta = (nearW - a.w) / (b.w - a.w);
    if (b.w < nearW) tb = (nearW - a.w) / (b.w - a.w);
    float4 ca = mix(a, b, ta), cb = mix(a, b, tb);
    float2 sa = ca.xy / ca.w * u.viewport * 0.5, sb = cb.xy / cb.w * u.viewport * 0.5;
    float2 d = sb - sa;
    float len = length(d);
    d = len > 1e-4 ? d / len : float2(1, 0);
    bool end = (id >> 1) == 1;
    float side = (id & 1) ? 1.0 : -1.0;
    float4 c = end ? cb : ca;
    float3 world = mix(l.a.xyz, l.b.xyz, end ? tb : ta);
    float behind = dot(u.plane, float4(world, 1));
    float strength = 1 - 0.85 * smoothstep(u.fade.x, u.fade.y, behind);
    bool live = int(l.a.w) == 20;
    float half_ = clamp(u.lineWidth / max(c.w, 0.5), 1.0, u.lineWidth) * (live ? 1.6 : 1.0) * 0.5;
    // One pixel of feather on each side replaces multisampling.
    float reach = half_ + 1;
    float2 offset = float2(-d.y, d.x) * side * reach + d * (end ? 0.5 : -0.5);
    o.position = c;
    o.position.xy += offset / (u.viewport * 0.5) * c.w;
    o.clip[0] = live ? behind : behind - 0.04;
    o.across = side * reach; o.width = half_;
    o.colour = float4(lineColour(int(l.a.w)), l.b.w * (live ? 1.0 : strength * (level ? 0.8 : 0.9)));
    return o;
}
fragment float4 lineFragment(LineFragment in [[stage_in]]) {
    float a = clamp(in.width + 0.5 - abs(in.across), 0.0, 1.0);
    return float4(in.colour.rgb, in.colour.a * a);
}
"""
#endif
