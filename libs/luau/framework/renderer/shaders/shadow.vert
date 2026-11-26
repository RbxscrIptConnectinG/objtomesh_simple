#version 450
// Depth-only pass of the shadow maps (renderer/shadows.luau): the model seen from the sun, only the position is read.
layout(location = 0) in vec3 inPos;
layout(push_constant) uniform PC {
    vec4 c0; vec4 c1; vec4 c2; vec4 c3;   // object space -> clip space of the shadow map, columns
} pc;
void main() {
    gl_Position = pc.c0 * inPos.x + pc.c1 * inPos.y + pc.c2 * inPos.z + pc.c3;
}
