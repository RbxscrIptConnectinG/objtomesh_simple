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

const float PI = 3.14159265;

// ---- sun + shadows (set 5, all zero = no sun: the old lighting) --------------------------------------------------------------------------------
bool sunLit() { return (int(sh.params.x + 0.5) & 4) != 0; }

float shadowCompare(sampler2D map, vec2 uv, float ref) {
    return textureLod(map, uv, 0.0).r >= ref ? 1.0 : 0.0;
}

// four depth comparisons blended by the sub-texel position (bilinear PCF, the maps are sampled with nearest filtering)
float shadowBilinear(sampler2D map, vec2 uv, float ref, float texel) {
    vec2 st = uv / texel - 0.5;
    vec2 base = floor(st);
    vec2 f = st - base;
    vec2 o = (base + 0.5) * texel;
    float a = shadowCompare(map, o, ref);
    float b = shadowCompare(map, o + vec2(texel, 0.0), ref);
    float c = shadowCompare(map, o + vec2(0.0, texel), ref);
    float d = shadowCompare(map, o + vec2(texel, texel), ref);
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

// 1 = lit, 0 = in shadow; outside the map (or behind its far plane) counts as lit. 3x3 bilinear taps, `radius` texels apart.
float shadowLookup(sampler2D map, vec4 clip, float bias, float texel, float radius) {
    vec3 p = clip.xyz / clip.w;
    vec2 uv = p.xy * 0.5 + 0.5;
    if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
    float ref = p.z - bias;
    float sum = 0.0;
    for (int j = -1; j <= 1; j++) {
        for (int i = -1; i <= 1; i++) {
            sum += shadowBilinear(map, uv + vec2(float(i), float(j)) * texel * radius, ref, texel);
        }
    }
    return sum / 9.0;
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
        float ssao = screenOcclusion();
        vec3 lit = sh.ambient.rgb * ssao + sh.sunColor.rgb * (ndl0 * sunVisibility(ndl0) * mix(1.0, ssao, sh.params4.x));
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
    vec3 ambient = (albedo.rgb * (1.0 - metal) * ambC + F0 * ambC * 0.4) * ao * ssao;
    vec3 direct = diffuse * ao + spec * ndl;
    direct *= sun ? sh.sunColor.rgb * sunVisibility(max(dot(Ng, L), 0.0)) * mix(1.0, ssao, sh.params4.x) : vec3(0.85);

    return vec4(ambient + direct, albedo.a);
}
