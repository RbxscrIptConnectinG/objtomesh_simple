// Outline around whatever is drawn in the layer (used by the `outlineContent` effect of ui.luau; it can also be used as a normal
// `shaders` effect). The stroke follows the alpha of the source: "outer" grows it outwards, "inner" is drawn inside the shape (over it),
// "center" straddles the edge. Run it twice (two chained effects) and the second outline wraps around the result of the first one.
#pragma setting color outlineColor 0 0 0 1
#pragma setting float thickness 2.0     // pixels
#pragma setting int join 0              // 0 = round, 1 = miter (square corners), 2 = bevel (cut corners)
#pragma setting int mode 0              // 0 = outer, 1 = center, 2 = inner

vec2 shapeDir(vec2 d, int kind) {
	if (kind == 1) {
		return d / max(max(abs(d.x), abs(d.y)), 0.0001);
	}
	if (kind == 2) {
		return d / max(max(abs(d.x), abs(d.y)), (abs(d.x) + abs(d.y)) * 0.70710678);
	}
	return d;
}

float if_grow(bool grow, float best, float a) {
	return grow ? max(best, a) : min(best, a);
}

// grow = true: the largest alpha within `radius` pixels (dilation); grow = false: the smallest (erosion). `start` is the alpha at uv.
float sweep(vec2 uv, float radius, float start, bool grow) {
	float best = start;
	for (int i = 1; i <= 24; i++) {
		if (float(i - 1) >= radius) {
			break;
		}
		float rr = min(float(i), radius);
		int taps = int(clamp(ceil(6.2831853 * rr), 8.0, 48.0));
		for (int k = 0; k < 48; k++) {
			if (k >= taps) {
				break;
			}
			float ang = 6.2831853 * float(k) / float(taps);
			vec2 d = shapeDir(vec2(cos(ang), sin(ang)), join) * rr;
			float a = source(uv + d * pixelSize).a;
			best = if_grow(grow, best, a);
		}
		if (grow ? best >= 0.999 : best <= 0.001) {
			break;
		}
	}
	return best;
}

vec4 effect(vec2 uv) {
	vec4 s = source(uv);
	float outer = (mode == 0) ? thickness : ((mode == 1) ? thickness * 0.5 : 0.0);
	float inner = (mode == 2) ? thickness : ((mode == 1) ? thickness * 0.5 : 0.0);
	if (thickness <= 0.0) {
		return s;
	}
	vec4 oc = vec4(outlineColor.rgb * outlineColor.a, outlineColor.a);
	vec4 res = s;
	if (inner > 0.0 && s.a > 0.001) {
		float eroded = sweep(uv, inner, s.a, false);
		float k = clamp(1.0 - eroded / s.a, 0.0, 1.0);
		res = s * (1.0 - outlineColor.a * k) + oc * s.a * k;
	}
	if (outer > 0.0 && s.a < 0.999) {
		float grown = sweep(uv, outer, s.a, true);
		float a = clamp(grown * 4.0, 0.0, 1.0);
		res = res + oc * a * (1.0 - s.a);
	}
	return res;
}
