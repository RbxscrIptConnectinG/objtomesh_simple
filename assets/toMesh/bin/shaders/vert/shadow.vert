#version 450
// Depth-only pass of the shadow maps (renderer/shadows.luau): the model seen from the sun, only the position is read (and the bones, for a skinned model).
#define SKIN_SET 0
#include "glsl/skin.glsl"
layout(location = 0) in vec3 inPos;
layout(location = 3) in uvec4 inBones;
layout(location = 4) in vec4 inWeights;
layout(push_constant) uniform PC {
    vec4 c0; vec4 c1; vec4 c2; vec4 c3;   // object space -> clip space of the shadow map, columns
    float skinned;                         // 1 = the vertices are moved by the bone palette (set 0)
} pc;
void main() {
    vec3 pos = inPos;
    if (pc.skinned > 0.5) {
        vec3 skinnedNormal;
        skinVertex(inPos, vec3(0.0, 1.0, 0.0), inBones, inWeights, pos, skinnedNormal);
    }
    gl_Position = pc.c0 * pos.x + pc.c1 * pos.y + pc.c2 * pos.z + pc.c3;
}
