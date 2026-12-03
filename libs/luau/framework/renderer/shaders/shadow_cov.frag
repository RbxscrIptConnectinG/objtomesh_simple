#version 450
// Shadow map -> blur input (renderer/shadows.luau, the pass after the depth pass of a shadow map): for every texel of the depth image
//   rgb = (coverage, coverage * depth, coverage * depth * depth)   where coverage = 1 where a caster was drawn (depth < 1), else 0
// These are the moments of a VARIANCE shadow map. They are blurred (a Gaussian or the dual Kawase blur, 32 bit floats) and shaders/material.glsl divides by the blurred coverage
// to get, around a point, the mean depth of the surfaces and their variance (the empty texels are left out of the average): with them it estimates how large a share of the
// neighbourhood lies in front of the point (Chebyshev), which is the soft shadow. A plain average of depths could not do that (it only moves the edge of the shadow).
layout(set = 0, binding = 0) uniform sampler2D depthTex;
layout(location = 0) out vec4 outColor;
void main() {
    float d = texelFetch(depthTex, ivec2(gl_FragCoord.xy), 0).r;
    float c = d < 0.99999 ? 1.0 : 0.0;
    outColor = vec4(c, c * d, c * d * d, 0.0);
}
