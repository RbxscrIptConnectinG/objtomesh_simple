// Material shading shared by model.frag and model_dither.frag (included; #include is resolved by shader.luau).
//
// Without any material map or value (flags & 47 == 0) the result is the old look: the vertex shader's lighting (vColor) times the base texture.
// With a normal / roughness / metalness / ambient-occlusion map the fragment is lit here: one directional light, GGX specular,
// Schlick fresnel, a constant ambient term (there is no environment map). The maps are sampled with plain linear filtering and use the
// red channel (roughness / metalness / occlusion); the normal map is tangent space. Tangents come from screen-space derivatives,
// so the mesh needs only positions, normals and UVs.
#include "filters.glsl"
#include "shadow.glsl"

layout(set = 0, binding = 0) uniform sampler2D tex;          // base colour
layout(set = 1, binding = 0) uniform sampler2D normalTex;
layout(set = 2, binding = 0) uniform sampler2D roughnessTex;
layout(set = 3, binding = 0) uniform sampler2D metalnessTex;
layout(set = 4, binding = 0) uniform sampler2D occlusionTex;
layout(set = 6, binding = 0) uniform sampler2D ssaoTex;       // screen space ambient occlusion of the view (red channel, 1 = open), see Renderer:drawOcclusion

layout(push_constant) uniform PCF {
    layout(offset = 96) uint mode;     // interpolation mode of the base texture, see filters.glsl
    uint flags;                        // 1 normal map, 2 roughness map, 4 metalness map, 8 occlusion map, 16 invert the normal map's green channel, 32 lit by this shader (roughness / metalness values without maps)
    float camX; float camY; float camZ; // camera position in object space
    float roughness;                   // multiplies the roughness map, or the roughness itself without a map
    float metalness;                   // same for metalness
    float occlusionStrength;           // 0 = ignore the occlusion map, 1 = full
} pcf;

layout(location = 0) in vec4 vColor;    // tint * simple vertex lighting (old look)
layout(location = 1) in vec2 vUV;
layout(location = 2) in vec3 vPos;      // object space
layout(location = 3) in vec3 vNormal;
layout(location = 4) in vec4 vTint;     // tint without lighting
layout(location = 5) in vec3 vLight;    // direction towards the light, object space

layout(location = 6) in vec4 vShadowDyn;    // position in the clip space of the dynamic / baked shadow map
layout(location = 7) in vec4 vShadowBaked;
layout(location = 8) in vec2 vUV2;      // lightmap uv

const float PI = 3.14159265;

// ---- sun + shadows (set 5, all zero = no sun: the old lighting) --------------------------------------------------------------------------------
bool sunLit() { return (int(sh.params.x + 0.5) & 4) != 0; }

// The shadow maps are blurred images, variance shadow maps (renderer/shadows.luau): rgb = the blurred moments (coverage, coverage * depth, coverage * depth^2) of the surfaces in
// the map. coverage = how much of the blurred neighbourhood holds a surface; dividing by it gives the mean depth and the variance of those surfaces (the empty texels are left out).
// Chebyshev's inequality then bounds the share of them that lies in front of the receiver (by more than the bias): x^2 / (x^2 + variance) with x = depth - bias - mean depth.
// With a receiver at depth t and a neighbourhood that is a share w at the depth of an occluder and the rest at t (the usual case: a floor in the map, a caster above it)
// this is exactly w, so the shadow fades in proportion to how much of the blur's area is covered, at any width. Outside the map (or behind its far plane) counts as lit.
// 1 = lit, 0 = in shadow after the lookup below. (`texel` and `radius` of shadowLookup are not needed any more: the softness is the blur of the image, one filtered fetch reads it.)
float shadowOcclusion(vec3 m, float depth, float bias) {
    float cover = clamp(m.x, 0.0, 1.0);
    if (cover < 1e-4) return 0.0;
    float mean = m.y / m.x;
    float x = depth - bias - mean;
    if (x <= 0.0) return 0.0;
    float variance = max(m.z / m.x - mean * mean, 0.0);
    float e = 0.5 * max(bias, 1e-5);
    return cover * x * x / (x * x + variance + e * e);
}

float shadowLookup(sampler2D map, vec4 clip, float bias, float texel, float radius) {
    vec3 p = clip.xyz / clip.w;
    vec2 uv = p.xy * 0.5 + 0.5;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
    return 1.0 - shadowOcclusion(texture(map, uv).rgb, p.z, bias);
}

// ndl: cosine between the (geometric) normal and the sun; the bias grows on slopes
float sunVisibility(float ndl) {
    int flags = int(sh.params.x + 0.5);
    if (ndl <= 0.0 || (flags & 3) == 0) return 1.0;
    // surfaces that face the sun at a grazing angle change depth faster from texel to texel: the bias grows with tan(angle between normal and sun)
    float tanTheta = min(sqrt(max(1.0 - ndl * ndl, 0.0)) / max(ndl, 0.05), 8.0);
    float v = 1.0;
    if ((flags & 1) != 0) v = min(v, shadowLookup(shadowDynTex, vShadowDyn, sh.params.y + sh.params3.x * tanTheta, sh.params.z, sh.params2.x));
    if ((flags & 2) != 0) v = min(v, shadowLookup(shadowBakedTex, vShadowBaked, sh.params2.z + sh.params3.y * tanTheta, sh.params.w, sh.params2.y));
    return mix(1.0, v, sh.sunColor.a);
}

// The "fill" of dynamic shadows: a moving object also blocks part of the sky and of the bounce light, not only the sun. The dynamic map's wide blur (shadowFillTex, sigma from
// sh.params5.y) gives that: 1 = nothing in the way, down to 1 - fill under a caster. It is applied to the light that is not the sun's.
float shadowFill(float ndl) {
    float k = sh.params2.w * sh.sunColor.a;
    int flags = int(sh.params.x + 0.5);
    // faces turned away from the sun are not filled, and the fill fades in over the first part of the way to the sun (not a hard switch at the terminator, which popped)
    float fade = smoothstep(0.0, 0.3, ndl);
    if (k <= 0.0 || (flags & 1) == 0 || (flags & 32) != 0 || fade <= 0.0) return 1.0;
    vec3 p = vShadowDyn.xyz / vShadowDyn.w;
    vec2 uv = p.xy * 0.5 + 0.5;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
    float reach = (1.0 + 0.7 * sh.params5.y) / (1.0 + 0.7 * sh.params2.x); // the fill's blur is wider than the shadow's: its bias grows with it
    float tanTheta = min(sqrt(max(1.0 - ndl * ndl, 0.0)) / max(ndl, 0.05), 8.0);
    float bias = sh.params.y + sh.params3.x * tanTheta * reach;
    return 1.0 - k * fade * shadowOcclusion(texture(shadowFillTex, uv).rgb, p.z, bias);
}

// The colour of the shadows follows the light: where the sun is blocked, the light that is not the sun's (sky, bounces, ambient) is pushed toward the colour opposite to the sun's
// (a warm sun gives cool shadows, a white sun none, no sun none). sh.params5.z = how far (0 = off, 1 = fully the opposite colour); `vis` = the sun's visibility (1 = lit, 0 = shadow).
vec3 shadowTint(float vis) {
    float k = sh.params5.z * (1.0 - vis);
    vec3 s = sh.sunColor.rgb;
    float l = dot(s, vec3(0.2126, 0.7152, 0.0722));
    if (k <= 0.0 || l < 1e-3) return vec3(1.0);
    vec3 c = 1.0 / max(s / l, vec3(0.25));
    c /= dot(c, vec3(0.2126, 0.7152, 0.0722));
    return mix(vec3(1.0), c, k);
}

bool lightmapped() { return (int(sh.params.x + 0.5) & 16) != 0; }

// The light of the lightmap atlas at this fragment (what the sun + the ambient light + the bounces gave it, for albedo 1). The atlas holds sqrt(light / scale) in rgb and the
// share of the sun in alpha; the dynamic shadow map (casters that move) darkens only that share. `ndl`: cosine of the geometric normal and the sun (for the shadow bias).
vec3 lightmapLight(float ndl, out float sunShare) {
    vec4 t = texture(lightmapTex, vUV2);
    sunShare = t.a;
    float vis = sunVisibility(ndl);
    // The atlas holds the total light and the sun's share of it (a luminance). Split it into the sun's part, which has the colour of the sun, and what is left, the sky and the
    // bounces, with THEIR colour (not the colour of the lit floor: the shadows would come out dull and washed out instead of warm). The shadow maps darken the sun's part,
    // the soft fill of the dynamic one the rest, which also takes the colour of the shadow.
    vec3 light = t.rgb * t.rgb * sh.params5.x;
    vec3 sunRGB = sh.sunColor.rgb;
    float sunLum = dot(sunRGB, vec3(0.2126, 0.7152, 0.0722));
    vec3 sunHue = sunLum > 1e-3 ? sunRGB / sunLum : vec3(1.0);
    vec3 direct = min(sunHue * (t.a * dot(light, vec3(0.2126, 0.7152, 0.0722))), light);
    return (light - direct) * shadowFill(ndl) * shadowTint(vis) + direct * vis;
}

// 1 = nothing in the way, down to 0 = fully occluded; draws that are not part of the occlusion pass get 1
float screenOcclusion() {
    if ((int(sh.params.x + 0.5) & 8) == 0) return 1.0;
    return texture(ssaoTex, gl_FragCoord.xy * sh.params4.yz).r;
}

vec4 shade() {
    vec4 base = sampleFiltered(tex, vUV, pcf.mode);
    bool sun = sunLit();
    if ((pcf.flags & 47u) == 0u) {
        if (!sun) return base * vColor;
        vec3 Ns = normalize(vNormal);
        if (!gl_FrontFacing) Ns = -Ns;
        float ndl0 = max(dot(Ns, normalize(vLight)), 0.0);
        if (lightmapped()) {
            float share;
            vec3 lm = lightmapLight(ndl0, share);
            return vec4(base.rgb * vTint.rgb * lm, base.a * vTint.a);
        }
        float ssao = screenOcclusion();
        float vis0 = sunVisibility(ndl0);
        vec3 lit = sh.ambient.rgb * ssao * shadowFill(ndl0) * shadowTint(vis0) + sh.sunColor.rgb * (ndl0 * vis0 * mix(1.0, ssao, sh.params4.x));
        return vec4(base.rgb * vTint.rgb * lit, base.a * vTint.a);
    }

    vec4 albedo = base * vTint;
    vec3 N = normalize(vNormal);
    if (!gl_FrontFacing) N = -N;
    vec3 Ng = N; // geometric normal (the normal map below changes N)

    if ((pcf.flags & 1u) != 0u) {
        // cotangent frame from derivatives (negated: Vulkan's dFdy points down the framebuffer)
        vec3 dp1 = dFdx(vPos), dp2 = dFdy(vPos);
        vec2 duv1 = dFdx(vUV), duv2 = dFdy(vUV);
        vec3 dp2perp = cross(dp2, N), dp1perp = cross(N, dp1);
        vec3 T = -(dp2perp * duv1.x + dp1perp * duv2.x);
        vec3 B = -(dp2perp * duv1.y + dp1perp * duv2.y);
        float invmax = inversesqrt(max(max(dot(T, T), dot(B, B)), 1e-20));
        vec3 m = texture(normalTex, vUV).xyz * 2.0 - 1.0;
        if ((pcf.flags & 16u) != 0u) m.y = -m.y;
        N = normalize(mat3(T * invmax, B * invmax, N) * m);
    }

    float rough = pcf.roughness;
    if ((pcf.flags & 2u) != 0u) rough *= texture(roughnessTex, vUV).r;
    rough = clamp(rough, 0.045, 1.0);
    float metal = pcf.metalness;
    if ((pcf.flags & 4u) != 0u) metal *= texture(metalnessTex, vUV).r;
    metal = clamp(metal, 0.0, 1.0);
    float ao = 1.0;
    if ((pcf.flags & 8u) != 0u) ao = mix(1.0, texture(occlusionTex, vUV).r, clamp(pcf.occlusionStrength, 0.0, 1.0));

    vec3 V = normalize(vec3(pcf.camX, pcf.camY, pcf.camZ) - vPos);
    vec3 L = normalize(vLight);
    vec3 H = normalize(L + V);
    float ndl = max(dot(N, L), 0.0);
    float ndv = max(dot(N, V), 1e-4);
    float ndh = max(dot(N, H), 0.0);
    float vdh = max(dot(V, H), 0.0);

    float a2 = pow(rough, 4.0);
    float dd = ndh * ndh * (a2 - 1.0) + 1.0;
    float D = a2 / (PI * dd * dd);
    float k = (rough + 1.0) * (rough + 1.0) / 8.0;
    float G = (ndl / (ndl * (1.0 - k) + k)) * (ndv / (ndv * (1.0 - k) + k));
    vec3 F0 = mix(vec3(0.04), albedo.rgb, metal);
    vec3 F = F0 + (1.0 - F0) * pow(1.0 - vdh, 5.0);
    vec3 spec = min(D * G * F * PI / (4.0 * ndv), vec3(8.0));
    vec3 diffuse = albedo.rgb * (1.0 - metal) * ndl;
    vec3 ambC = sun ? sh.ambient.rgb : vec3(0.3);
    float ssao = sun ? screenOcclusion() : 1.0;
    float fill = sun ? shadowFill(max(dot(Ng, L), 0.0)) : 1.0;
    float vis = sun ? sunVisibility(max(dot(Ng, L), 0.0)) : 1.0;
    vec3 ambient = (albedo.rgb * (1.0 - metal) * ambC + F0 * ambC * 0.4) * ao * ssao * fill * (sun ? shadowTint(vis) : vec3(1.0));
    vec3 direct = diffuse * ao + spec * ndl;
    direct *= sun ? sh.sunColor.rgb * vis * mix(1.0, ssao, sh.params4.x) : vec3(0.85);
    if (sun && lightmapped()) {
        // the baked light replaces the ambient term and the diffuse sun term; the sun's specular stays, where the atlas says the sun reaches this point
        float share;
        vec3 lm = lightmapLight(max(dot(Ng, L), 0.0), share);
        ambient = (albedo.rgb * (1.0 - metal) * lm + F0 * ambC * 0.4) * ao * ssao;
        direct = spec * ndl * sh.sunColor.rgb * clamp(share * 2.0, 0.0, 1.0);
    }

    return vec4(ambient + direct, albedo.a);
}
