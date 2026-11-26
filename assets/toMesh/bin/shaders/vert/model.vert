#version 450
#include "../glsl/shadow.glsl"
layout(location = 0) in vec3 inPos;
layout(location = 1) in vec3 inNormal;
layout(location = 2) in vec2 inUV;
layout(push_constant) uniform PC {
    vec4 c0; vec4 c1; vec4 c2; vec4 c3;   // MVP columns
    vec3 light;                            // light direction in object space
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
invariant gl_Position; // same result as highlight.vert (the highlight fill pass depends on equal depth)
void main() {
    gl_Position = pc.c0 * inPos.x + pc.c1 * inPos.y + pc.c2 * inPos.z + pc.c3;
    float intensity = 0.65 + 0.35 * dot(inNormal, pc.light);
    vColor = vec4(pc.color.rgb * intensity, pc.color.a);
    vUV = inUV;
    vPos = inPos;
    vNormal = inNormal;
    vTint = pc.color;
    vLight = pc.light;
    vShadowDyn = sh.dyn * vec4(inPos, 1.0);
    vShadowBaked = sh.baked * vec4(inPos, 1.0);
}
