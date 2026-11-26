#version 450
#include "material.glsl"
layout(location = 0) out vec4 outColor;
void main() { outColor = shade(); }
