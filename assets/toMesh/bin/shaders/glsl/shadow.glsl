// Sun lighting and shadow data of one draw (included by model.vert and material.glsl). Descriptor set 5, see renderer/shadows.luau.
// Draws without a sun (ModelView, scenes without `sun`) get an all-zero block: flags = 0, so the old lighting is used.
layout(set = 5, binding = 0, std140) uniform ShadowBlock {
    mat4 dyn;       // object space -> clip space of the dynamic shadow map (moving objects, redrawn every frame)
    mat4 baked;     // object space -> clip space of the baked shadow map (static objects, drawn once by bake)
    vec4 sunColor;  // rgb = sun colour * intensity, a = shadow strength 0..1
    vec4 ambient;   // rgb = ambient light colour
    vec4 params;    // x = flags (1 dynamic map valid, 2 baked map valid, 4 lit by the sun), y = dynamic bias, z = dynamic texel size, w = baked texel size
    vec4 params2;   // x = dynamic filter radius (texels), y = baked filter radius, z = baked bias
} sh;
layout(set = 5, binding = 1) uniform sampler2D shadowDynTex;
layout(set = 5, binding = 2) uniform sampler2D shadowBakedTex;
