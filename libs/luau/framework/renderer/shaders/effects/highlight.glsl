// Highlight of a model, step 3 of 3 (made by Renderer:drawHighlight; not meant to be used as a normal `shaders` effect).
// The layer holds the mask written by highlight.frag: alpha 1 where a model was drawn, red 1 where the highlighted model is visible, green + blue = depth (16 bit).
// highlight_seed.glsl and highlight_jump.glsl ran before this: every pixel now knows the position of the nearest pixel of the model (a jump flood, so the cost does not
// grow with the thickness). Here that becomes the fill over the model and, around it, an outline that fades by the exact distance, so its edge is smooth at any
// thickness (up to 32 px). style picks its shape: round (circle), miter (square, sharp corners) or bevel (octagon, cut corners). With occluded = 1 the outline is hidden where another model is in front of that nearest point of the model, like the model itself.
// original() is the mask, source() the nearest seeds.
#pragma setting color fillColor 1 0 0 0.5
#pragma setting color outlineColor 1 1 1 1
#pragma setting float thickness 2.0     // pixels, up to 32
#pragma setting int occluded 1          // 1 = hidden behind closer models, 0 = always on top
#pragma setting int style 0             // 0 = round, 1 = miter, 2 = bevel (same as in highlight_jump.glsl)

const float DEPTH_BIAS = 8.0;           // in steps of 1/65535 of the depth range: surfaces that touch the model (a floor under its feet) do not hide the outline

bool isModel(vec4 t) {
	return t.a > 0.5 && t.r > 0.5;
}

float depthOf(vec4 t) {
	return floor(t.g * 255.0 + 0.5) * 256.0 + floor(t.b * 255.0 + 0.5);
}

float dist(vec2 d) {
	vec2 a = abs(d);
	if (style == 1) {
		return max(a.x, a.y);
	}
	if (style == 2) {
		return max(max(a.x, a.y), (a.x + a.y) * 0.70710678);
	}
	return length(d);
}

vec4 effect(vec2 uv) {
	vec4 here = original(uv);
	if (isModel(here)) {
		return vec4(fillColor.rgb * fillColor.a, fillColor.a);
	}
	if (thickness <= 0.0 || outlineColor.a <= 0.0) {
		return vec4(0.0);
	}
	ivec4 b = ivec4(source(uv) * 255.0 + 0.5);
	int sx = (b.x << 8) | b.y;
	int sy = (b.z << 8) | b.w;
	if (sx <= 0 || sy <= 0) {
		return vec4(0.0);                           // no model pixel anywhere near
	}
	ivec2 seed = ivec2(sx - 1, sy - 1);
	float reach = min(thickness, 32.0) + 1.0;       // the edge of the outline fades over the last pixel
	float cover = clamp(reach - dist(vec2(seed - ivec2(uv * resolution))), 0.0, 1.0);
	if (cover <= 0.0) {
		return vec4(0.0);
	}
	// a model in front of the nearest point of the highlighted one hides the outline here
	if (occluded != 0 && here.a > 0.5) {
		vec4 t = original((vec2(seed) + 0.5) * pixelSize);
		if (depthOf(here) + DEPTH_BIAS < depthOf(t)) {
			return vec4(0.0);
		}
	}
	return vec4(outlineColor.rgb * outlineColor.a * cover, outlineColor.a * cover);
}
