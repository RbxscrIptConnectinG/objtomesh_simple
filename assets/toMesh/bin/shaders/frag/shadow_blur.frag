#version 450
// One direction of the Gaussian blur of a shadow map (renderer/shadows.luau) for the NARROW blur (small softness; wide ones use shadow_kawase.frag).
// Run twice (horizontal, vertical) on the output of shadow_cov.frag, or once (sigma 0) to copy a smaller image to full size.
// Pairs of neighbouring taps are read with ONE bilinear fetch placed between them (so a radius of 3 sigma costs about 1.5 sigma fetches per direction and sigma).
// Push constants: p0.xy = the step of one texel along the blur direction in uv units ((1/size, 0) or (0, 1/size)), p0.z = sigma in texels (0 = just read the image,
// bilinearly: used when a smaller image is the source), p1.xy = 1 / size of the image that is written.
layout(set = 0, binding = 0) uniform sampler2D src;
layout(push_constant) uniform Blur {
    vec4 p0;
    vec4 p1;
} pc;
layout(location = 0) out vec4 outColor;

vec4 gaussian(vec2 uv, float sigma) {
    vec4 sum = texture(src, uv);
    if (sigma <= 0.01) return sum;
    float k = -0.5 / (sigma * sigma);
    int radius = int(min(ceil(3.0 * sigma), 128.0));
    float total = 1.0;
    for (int i = 1; i <= radius; i += 2) {
        float a = exp(k * float(i) * float(i));
        float b = (i + 1 <= radius) ? exp(k * float(i + 1) * float(i + 1)) : 0.0;
        float w = a + b;
        float off = (float(i) * a + float(i + 1) * b) / w;
        vec2 o = pc.p0.xy * off;
        sum += (texture(src, uv + o) + texture(src, uv - o)) * w;
        total += 2.0 * w;
    }
    return sum / total;
}

void main() {
    outColor = gaussian(gl_FragCoord.xy * pc.p1.xy, pc.p0.z);
}
