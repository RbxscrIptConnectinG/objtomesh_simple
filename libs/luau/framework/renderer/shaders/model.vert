#version 450
#include "shadow.glsl"
#include "skin.glsl"
layout(location = 0) in vec3 inPos;
layout(location = 1) in vec3 inNormal;
layout(location = 2) in vec2 inUV;
layout(location = 3) in uvec4 inBones;        // bone numbers and weights (all zero without a skeleton), see skin.glsl
layout(location = 4) in vec4 inWeights;
layout(location = 5) in vec2 inUV2;           // lightmap uv (zero for models without a lightmap)
layout(push_constant) uniform PC {
    vec4 c0; vec4 c1; vec4 c2; vec4 c3;   // MVP columns
    vec3 light;                            // light direction in object space
    float skinned;                         // 1 = the vertices are moved by the bone palette (set 7)
    vec4 color;
} pc;
layout(location = 0) out vec4 vColor;
layout(location = 1) out vec2 vUV;
layout(location = 2) out vec3 vPos;
layout(location = 3) out vec3 vNormal;
layout(location = 4) out vec4 vTint;
layout(location = 5) out vec3 vLight;
layout(location = 6) out vec4 vShadowDyn;     // position in the clip space of the shadow maps (only used when the sun lights the draw)
layout(location = 7) out vec4 vShadowBaked;
layout(location = 8) out vec2 vUV2;
invariant gl_Position; // same result as highlight.vert (the highlight fill pass depends on equal depth)
void main() {
    vec3 pos = inPos;
    vec3 normal = inNormal;
    if (pc.skinned > 0.5) {
        skinVertex(inPos, inNormal, inBones, inWeights, pos, normal);
    }
    gl_Position = pc.c0 * pos.x + pc.c1 * pos.y + pc.c2 * pos.z + pc.c3;
    float intensity = 0.65 + 0.35 * dot(normal, pc.light);
    vColor = vec4(pc.color.rgb * intensity, pc.color.a);
    vUV = inUV;
    vUV2 = inUV2;
    vPos = pos;
    vNormal = normal;
    vTint = pc.color;
    vLight = pc.light;
    vShadowDyn = sh.dyn * vec4(pos, 1.0);
    vShadowBaked = sh.baked * vec4(pos, 1.0);
}
