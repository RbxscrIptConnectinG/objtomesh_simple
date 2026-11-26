#version 450
// Highlight mask: the highlight of a model is made in two steps. First the models of the view are drawn into an image with this shader (depth tested, so
// only what is nearest stays), then effects/highlight.glsl turns that image into the fill and the outline.
//   red   1 = the highlighted model, 0 = another model that can hide it
//   green, blue   the depth of the surface as a 16 bit number (green = high byte)
//   alpha 1 wherever a model was drawn
layout(location = 0) in vec4 vColor;
layout(location = 0) out vec4 outColor;
void main() {
    float d = clamp(gl_FragCoord.z, 0.0, 1.0) * 65535.0;
    float hi = floor(d / 256.0);
    float lo = floor(d - hi * 256.0);
    outColor = vec4(vColor.r, hi / 255.0, lo / 255.0, 1.0);
}
