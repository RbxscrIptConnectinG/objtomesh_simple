// Highlight of a model, step 3 of 3 (made by Renderer:drawHighlight; not meant to be used as a normal `shaders` effect).
// The layer holds the mask written by highlight.frag: alpha 1 where a model was drawn, red 1 where the highlighted model is visible, green + blue = depth (16 bit).
// highlight_seed.glsl and highlight_jump.glsl ran before this: every pixel now knows the position of the nearest pixel of the model (a jump flood, so the cost does not
// grow with the thickness). Here that becomes the fill over the model and, around it, an outline that fades by the exact distance, so its edge is smooth at any
// thickness (up to 32 px). style picks its shape: round (circle), miter (square, sharp corners) or bevel (octagon, cut corners). With occluded = 1 the outline is hidden where another model is in front of that nearest point of the model, like the model itself.
// original() is the mask, source() the nearest seeds.
// Resolution: the layer (mask, seeds, jump flood) may run at a lower resolution than this pass (`resolution` of the highlight, see fx.luau); this pass is the one that
// runs at the window's size. It reads the low resolution images at the texel centre where they hold data that cannot be filtered (seeds, depths), measures the distance
// from the exact position (so the outline is smooth at the window's resolution), and gets a smooth edge of the fill from the filtered mask. `thickness` is in window pixels.
// A seed is a whole small pixel, so measuring from one seed alone gives a staircase of rounded blocks. With sharp = 0 the distance is blended bilinearly between the four small pixels
// around this position (each measured with its own seed), which turns the stairs into slopes; with sharp = 1 the small pixel's centre is used for everything (fill, outline, occlusion): hard pixels.
#pragma setting color fillColor 1 0 0 0.5
#pragma setting color outlineColor 1 1 1 1
#pragma setting float thickness 2.0     // pixels, up to 32
#pragma setting int occluded 1          // 1 = hidden behind closer models, 0 = always on top
#pragma setting int style 0             // 0 = round, 1 = miter, 2 = bevel (same as in highlight_jump.glsl)
#pragma setting int sharp 0             // only when the layer runs at a lower resolution: 0 = smooth (the distance is blended between neighbouring small pixels), 1 = sharp (everything is measured at the centre of the small pixel: a pixelated look)

const float DEPTH_BIAS = 8.0;           // in steps of 1/65535 of the depth range: surfaces that touch the model (a floor under its feet) do not hide the outline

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

// Distance (window pixels) from the position p (layer pixels) to the nearest model pixel as the small pixel `texel` sees it; false when that pixel knows no seed.
bool distFrom(vec2 texel, vec2 p, float k, vec2 ls, out float d) {
	ivec4 b = ivec4(source((floor(texel) + 0.5) / ls) * 255.0 + 0.5);
	int sx = (b.x << 8) | b.y;
	int sy = (b.z << 8) | b.w;
	if (sx <= 0 || sy <= 0) {
		return false;
	}
	vec2 seed = vec2(sx - 1, sy - 1);
	// the square of the seed pixel, so the outline starts at the model's edge
	d = dist(max(abs(p - (seed + 0.5)) - 0.5, 0.0)) / k;
	return true;
}

vec4 effect(vec2 uv) {
	vec2 ls = originalSize();                       // the size of the layer's images
	float k = min(ls.x / resolution.x, 1.0);        // layer pixels per pixel of this pass: 1 = the same size, below 1 = the layer ran at a lower resolution
	bool lowRes = k < 0.999;
	if (sharp != 0 && lowRes) {
		uv = (floor(uv * ls) + 0.5) / ls;           // sharp: everything below happens at the centre of the small pixel
	}
	vec2 p = uv * ls;                               // this pixel in layer pixels
	vec2 tc = (floor(p) + 0.5) / ls;                // centre of the layer pixel it lies in (seeds and depths are read there, they cannot be filtered)

	// how much of this pixel is the highlighted model: the filtered red of the mask, sharpened to about one pixel of this pass (k = 1: exactly 0 or 1)
	float inside = clamp((original(uv).r - 0.5) / k + 0.5, 0.0, 1.0);
	vec4 fill = vec4(fillColor.rgb * fillColor.a, fillColor.a) * inside;
	if (inside >= 1.0 || thickness <= 0.0 || outlineColor.a <= 0.0) {
		return fill;
	}
	// distance from this position to the nearest model pixel, in pixels of this pass
	float d = 0.0;
	if (lowRes && sharp == 0) {
		vec2 f = p - 0.5;                           // between the centres of four small pixels
		vec2 i0 = floor(f);
		vec2 w = f - i0;
		float sum = 0.0;
		float wsum = 0.0;
		for (int j = 0; j < 2; j++) {
			for (int i = 0; i < 2; i++) {
				float wt = (i == 1 ? w.x : 1.0 - w.x) * (j == 1 ? w.y : 1.0 - w.y);
				float dd;
				if (wt > 0.0 && distFrom(i0 + vec2(i, j), p, k, ls, dd)) {
					sum += wt * dd;
					wsum += wt;
				}
			}
		}
		if (wsum <= 0.0) {
			return fill;                            // no model pixel anywhere near
		}
		d = sum / wsum;
	} else if (!distFrom(p, p, k, ls, d)) {
		return fill;                                // no model pixel anywhere near
	}
	float cover = (sharp != 0 && lowRes)
		? step(d, min(thickness, 32.0))               // sharp: the outline ends on the small pixel grid, no fade
		: clamp(min(thickness, 32.0) + 0.5 - d, 0.0, 1.0);   // the edge of the outline fades over one pixel
	if (cover <= 0.0) {
		return fill;
	}
	// a model in front of the nearest point of the highlighted one hides the outline here
	if (occluded != 0) {
		vec4 here = original(tc);
		if (here.a > 0.5) {
			ivec4 b = ivec4(source(tc) * 255.0 + 0.5);
			vec2 seed = vec2((b.x << 8) | b.y, (b.z << 8) | b.w) - 1.0;
			vec4 t = original((seed + 0.5) / ls);
			if (depthOf(here) + DEPTH_BIAS < depthOf(t)) {
				return fill;
			}
		}
	}
	return fill + vec4(outlineColor.rgb * outlineColor.a, outlineColor.a) * (cover * (1.0 - inside));
}
