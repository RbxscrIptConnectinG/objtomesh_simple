#version 450
// One step of the dual Kawase blur of a shadow map (renderer/shadows.luau): a fast wide blur that works on a chain of images, each half the size of the one before.
//   down (p0.z = 0): reads the bigger image, writes the half-size one. 4 corner taps (weight 1/8 each) + the centre (4/8).
//   up   (p0.z = 1): reads the smaller image, writes the double-size one. 4 taps along the axes (2/12 each) + 4 diagonal taps (1/12 each).
// Every tap is a bilinear fetch, so a few taps cover a wide area, and the width grows with the number of levels, not with the cost per pixel.
// Push constants: p0.x = size of one texel of the image that is read, in uv units (1 / its size), p0.y = offset (1 = the usual spread; the blur width scales with it),
// p0.z = 0 down / 1 up, p1.xy = 1 / size of the image that is written.
// The images hold the moments of shadow_cov.frag: they are averaged, so the weights below add up to one.
layout(set = 0, binding = 0) uniform sampler2D src;
layout(push_constant) uniform Kawase {
    vec4 p0;
    vec4 p1;
} pc;
layout(location = 0) out vec4 outColor;

void main() {
    vec2 uv = gl_FragCoord.xy * pc.p1.xy;
    float t = pc.p0.x * pc.p0.y;
    if (pc.p0.z < 0.5) {
        vec4 s = texture(src, uv) * 4.0;
        s += texture(src, uv + vec2(-t, -t));
        s += texture(src, uv + vec2(t, -t));
        s += texture(src, uv + vec2(-t, t));
        s += texture(src, uv + vec2(t, t));
        outColor = s * (1.0 / 8.0);
    } else {
        float h = 0.5 * t;
        vec4 s = texture(src, uv + vec2(-t, 0.0)) + texture(src, uv + vec2(t, 0.0)) + texture(src, uv + vec2(0.0, -t)) + texture(src, uv + vec2(0.0, t));
        s *= 2.0;
        s += texture(src, uv + vec2(-h, -h));
        s += texture(src, uv + vec2(h, -h));
        s += texture(src, uv + vec2(-h, h));
        s += texture(src, uv + vec2(h, h));
        outColor = s * (1.0 / 12.0);
    }
}
