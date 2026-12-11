#version 450
// Background sky (Renderer:drawSky, scene/skybox.luau): a full-screen triangle (fx.vert) that looks up the skybox in the direction of every pixel.
// The six faces live in ONE RGBA16F texture (3 x 2 faces: right, left, top / bottom, front, back; linear light, values may be above 1). The face / uv rule (and the orientation code:
// turns, mirroring, swapped faces) is the same as SkySample.sample on the CPU. The colour is exposed, tone mapped and brought back to the display's encoding (the models are not tone
// mapped, so "None" shows an LDR sky as authored). The sun (a disc with a glow) is put over it in display colours, so exposure and tone mapping do not dim it.
layout(set = 0, binding = 0) uniform sampler2D atlas;
layout(push_constant) uniform Sky {
    vec4 right; // xyz = camera right (sky space), w = tan(half fov) across the view
    vec4 up;    // xyz = camera up, w = tan(half fov) up
    vec4 fwd;   // xyz = camera forward, w = exposure
    vec4 misc;  // x = tonemap (0 none: clamp, 1 Reinhard, 2 ACES), y = half a texel of a face (0..1 units, keeps the filter inside the face), z = 1 / display gamma
    vec4 sunDir;   // xyz = direction towards the sun (sky space), w = angular radius of its disc in radians (0 = no sun)
    vec4 sunColor; // rgb = colour (display), a = glow 0..1
    uvec4 flags;   // x = orientation code: per face (index = atlas cell) 4 bits: quarter turns clockwise (2 bits), mirror left-right, mirror top-bottom; bit 24: left <-> right, bit 25: front <-> back
} pc;
layout(location = 0) in vec2 vUV;
layout(location = 0) out vec4 outColor;

vec3 acesFilm(vec3 x) { // Narkowicz fit
    return clamp((x * (2.51 * x + 0.03)) / (x * (2.43 * x + 0.59) + 0.14), 0.0, 1.0);
}

void main() {
    vec2 ndc = vec2(vUV.x * 2.0 - 1.0, 1.0 - vUV.y * 2.0);
    vec3 d = normalize(pc.fwd.xyz + pc.right.xyz * (ndc.x * pc.right.w) + pc.up.xyz * (ndc.y * pc.up.w));
    vec3 a = abs(d);
    float face;
    vec2 uv;
    if (a.x >= a.y && a.x >= a.z) {
        if (d.x > 0.0) { face = 0.0; uv = vec2(0.5 + 0.5 * d.z / a.x, 0.5 - 0.5 * d.y / a.x); }
        else           { face = 1.0; uv = vec2(0.5 - 0.5 * d.z / a.x, 0.5 - 0.5 * d.y / a.x); }
    } else if (a.y >= a.z) {
        if (d.y > 0.0) { face = 2.0; uv = vec2(0.5 + 0.5 * d.x / a.y, 0.5 - 0.5 * d.z / a.y); }
        else           { face = 3.0; uv = vec2(0.5 + 0.5 * d.x / a.y, 0.5 + 0.5 * d.z / a.y); }
    } else {
        if (d.z < 0.0) { face = 4.0; uv = vec2(0.5 + 0.5 * d.x / a.z, 0.5 - 0.5 * d.y / a.z); }
        else           { face = 5.0; uv = vec2(0.5 - 0.5 * d.x / a.z, 0.5 - 0.5 * d.y / a.z); }
    }
    uint code = pc.flags.x;
    if (code != 0u) {
        if (face < 1.5) { // right / left
            if (((code >> 24) & 1u) == 1u) face = 1.0 - face;
        } else if (face > 3.5) { // front / back
            if (((code >> 25) & 1u) == 1u) face = 9.0 - face;
        }
        uint bits = (code >> (uint(face + 0.5) * 4u)) & 15u;
        if ((bits & 4u) != 0u) uv.x = 1.0 - uv.x;
        if ((bits & 8u) != 0u) uv.y = 1.0 - uv.y;
        uint turns = bits & 3u;
        if (turns == 1u)      uv = vec2(uv.y, 1.0 - uv.x);
        else if (turns == 2u) uv = vec2(1.0 - uv.x, 1.0 - uv.y);
        else if (turns == 3u) uv = vec2(1.0 - uv.y, uv.x);
    }
    uv = clamp(uv, vec2(pc.misc.y), vec2(1.0 - pc.misc.y));
    vec2 cell = vec2(mod(face, 3.0), floor(face / 3.0));
    vec3 c = texture(atlas, (cell + uv) / vec2(3.0, 2.0)).rgb * pc.fwd.w;
    int mode = int(pc.misc.x + 0.5);
    if (mode == 1) {
        c = c / (1.0 + c);
    } else if (mode == 2) {
        c = acesFilm(c);
    }
    c = pow(clamp(c, 0.0, 1.0), vec3(pc.misc.z));
    float radius = pc.sunDir.w;
    if (radius > 0.0) {
        float ang = acos(clamp(dot(d, normalize(pc.sunDir.xyz)), -1.0, 1.0));
        float disc = 1.0 - smoothstep(radius * 0.85, radius, ang);
        float sigma = radius * 4.0;
        float halo = pc.sunColor.a * exp(-(ang * ang) / (2.0 * sigma * sigma));
        c = clamp(mix(c + pc.sunColor.rgb * halo, pc.sunColor.rgb, disc), 0.0, 1.0);
    }
    // a little noise against banding in smooth gradients (one 8-bit step)
    float n = fract(52.9829189 * fract(dot(gl_FragCoord.xy, vec2(0.06711056, 0.00583715))));
    outColor = vec4(c + (n - 0.5) / 255.0, 1.0);
}
