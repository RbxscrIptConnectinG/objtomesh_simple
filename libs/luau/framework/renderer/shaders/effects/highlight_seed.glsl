// Highlight, step 1 of 3 (see highlight.glsl; made by Renderer:drawHighlight, not meant to be used as a normal `shaders` effect).
// The layer holds the highlight mask (highlight.frag): every pixel of the highlighted model becomes a "seed" that stores its own position for the jump flood.
// Seed encoding (used by highlight_jump.glsl and highlight.glsl too): x + 1 in red / green and y + 1 in blue / alpha, each as high / low byte; all zero = no seed.
vec4 effect(vec2 uv) {
	vec4 t = source(uv);
	if (t.a > 0.5 && t.r > 0.5) {
		ivec2 v = ivec2(uv * resolution) + 1;
		return vec4(float(v.x >> 8), float(v.x & 255), float(v.y >> 8), float(v.y & 255)) / 255.0;
	}
	return vec4(0.0);
}
