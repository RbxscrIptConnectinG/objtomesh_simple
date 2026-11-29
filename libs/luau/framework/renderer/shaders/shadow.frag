#version 450
// Translucent casters (renderer/shadows.luau): the shadow pass writes a fragment only where a 4x4 ordered pattern is below the caster's opacity, so a half
// transparent model fills half of the shadow map's texels with its depth. The shadow filter of the model shaders (softness) averages those texels, which gives a
// shadow that is lighter in proportion to the transparency, like light shining through. Translucent casters over each other add up like real transmittance:
// every caster has its own shift of the pattern (a rotation of the thresholds by the golden ratio), so their texels are not the same ones.
layout(push_constant) uniform PC {
    layout(offset = 80) vec4 caster;   // x = opacity 0..1, y = number of the caster in the pass
} pc;
void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    int x = p.x & 3;
    int y = p.y & 3;
    int b = (((x ^ y) & 1) << 3) | ((y & 1) << 2) | ((((x ^ y) >> 1) & 1) << 1) | ((y >> 1) & 1); // 4x4 Bayer index 0..15
    float t = fract((float(b) + 0.5) / 16.0 + pc.caster.y * 0.61803398875);
    if (t >= pc.caster.x) {
        discard;
    }
}
