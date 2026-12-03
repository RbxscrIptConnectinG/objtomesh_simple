// Sun lighting and shadow data of one draw (included by model.vert and material.glsl). Descriptor set 5, see renderer/shadows.luau.
// Draws without a sun (ModelView, scenes without `sun`) get an all-zero block: flags = 0, so the old lighting is used.
// The shadow maps are read as BLURRED images (see renderer/shadows.luau): rgb = the moments (coverage, coverage * depth, coverage * depth^2) blurred by the softness (variance shadow maps);
// shadowFillTex = the same blurred wider (the fill; dynamic map only). material.glsl turns them into a soft shadow.
// flags: 1 dynamic map valid, 2 baked map valid, 4 lit by the sun, 8 darkened by ambient occlusion, 16 lit by the lightmap atlas, 32 no shadow fill on this draw.
layout(set = 5, binding = 0, std140) uniform ShadowBlock {
    mat4 dyn;       // object space -> clip space of the dynamic shadow map (moving objects, redrawn every frame)
    mat4 baked;     // object space -> clip space of the baked shadow map (static objects, drawn once by bake)
    vec4 sunColor;  // rgb = sun colour * intensity, a = shadow strength 0..1
    vec4 ambient;   // rgb = ambient light colour
    vec4 params;    // x = flags (1 dynamic map valid, 2 baked map valid, 4 lit by the sun, 8 darkened by ambient occlusion), y = dynamic bias, z = dynamic texel size, w = baked texel size
    vec4 params2;   // x = dynamic filter radius (texels), y = baked filter radius, z = baked bias, w = shadow fill (how much sky / bounce light a dynamic shadow also takes away, 0..1)
    vec4 params3;   // x = dynamic slope bias, y = baked slope bias (depth change per texel along the filter's reach, multiplied by tan(angle to the sun))
    vec4 params4;   // x = how much ambient occlusion also darkens the sunlight (0..1), yz = 1 / framebuffer size (to read the occlusion image at gl_FragCoord)
    vec4 params5;   // x = scale of the lightmap atlas (flag 16): light = (rgb * rgb) * scale, a = the sun's share of it; y = radius of the shadow fill in dynamic map texels, z = shadow tint (how far the non-sun light in shadows moves toward the colour opposite to the sun's, 0..1)
} sh;
layout(set = 5, binding = 1) uniform sampler2D shadowDynTex;
layout(set = 5, binding = 2) uniform sampler2D shadowBakedTex;
layout(set = 5, binding = 3) uniform sampler2D lightmapTex;   // baked light of the static models (scene/lightmap.luau), read at the second uv set
layout(set = 5, binding = 4) uniform sampler2D shadowFillTex; // the wide blur of the dynamic map (the fill), moments like the maps above
