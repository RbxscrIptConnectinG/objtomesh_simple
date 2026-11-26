#version 450
// Depth for ambient occlusion (Renderer:drawOcclusion): the opaque models of a view are drawn into an image with this shader (depth tested, so only what is nearest
// stays), then effects/ssao.glsl and effects/ssao_blur.glsl turn that image into the occlusion the model shaders read.
//   red, green, blue   the distance of the surface from the camera plane (the view space depth, = w of the clip position), as a 24 bit number (red = high byte),
//                      in steps of range / 16777215 world units
//   alpha              1 wherever a model was drawn
// The range (usually the camera's far plane) comes in the colour's red channel of the vertex push constant (highlight.vert hands it over as vColor).
layout(location = 0) in vec4 vColor;
layout(location = 0) out vec4 outColor;
void main() {
    float z = 1.0 / gl_FragCoord.w;
    float v = clamp(z / max(vColor.r, 1e-6), 0.0, 1.0) * 16777215.0;
    float hi = floor(v / 65536.0);
    v -= hi * 65536.0;
    float mid = floor(v / 256.0);
    float lo = floor(v - mid * 256.0);
    outColor = vec4(hi, mid, lo, 255.0) / 255.0;
}
