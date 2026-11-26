#version 450
#include "../glsl/material.glsl"
layout(location = 0) out vec4 outColor;
void main() { outColor = shade(); }
