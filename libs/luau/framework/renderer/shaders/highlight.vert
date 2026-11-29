#version 450
#include "skin.glsl"
layout(location = 0) in vec3 inPos;
layout(location = 1) in vec3 inNormal;
layout(location = 2) in vec2 inUV;
layout(location = 3) in uvec4 inBones;
layout(location = 4) in vec4 inWeights;
layout(push_constant) uniform PC {
    vec4 c0; vec4 c1; vec4 c2; vec4 c3;   // MVP columns
    vec3 light;
    float skinned;                         // 1 = the vertices are moved by the bone palette (set 7, see skin.glsl)
    vec4 color;                            // r = 1 for the highlighted model, 0 for a model that may hide it (see highlight.frag)
} pc;
layout(location = 0) out vec4 vColor;
void main() {
    vec3 pos = inPos;
    if (pc.skinned > 0.5) {
        vec3 skinnedNormal;
        skinVertex(inPos, inNormal, inBones, inWeights, pos, skinnedNormal);
    }
    gl_Position = pc.c0 * pos.x + pc.c1 * pos.y + pc.c2 * pos.z + pc.c3;
    vColor = pc.color;
}
