// Highlight, step 2 of 3: one pass of the jump flood (see highlight.glsl). Every pixel looks at the 3x3 pixels around it at distance `jump` and keeps the seed that is
// nearest to it (by the distance of the outline style). Passes with jump = 32, 16, ... 2, 1 (and one more 1) leave every pixel with (nearly) the nearest seed, whatever the distance, in a few cheap passes.
#pragma setting int jump 1
#pragma setting int style 0             // outline style, the same distance as in highlight.glsl: 0 = round, 1 = miter, 2 = bevel

// distance of an offset from a seed: round = circle, miter = square (sharp corners), bevel = octagon (cut corners)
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

bool seedAt(vec2 pix, out ivec2 seed) {
	vec4 t = source(pix * pixelSize);
	ivec4 b = ivec4(t * 255.0 + 0.5);
	int x = (b.x << 8) | b.y;
	int y = (b.z << 8) | b.w;
	seed = ivec2(x - 1, y - 1);
	return x > 0 && y > 0;
}

vec4 effect(vec2 uv) {
	ivec2 me = ivec2(uv * resolution);
	ivec2 best = ivec2(0);
	float bestD = 1e20;
	bool found = false;
	for (int j = -1; j <= 1; j++) {
		for (int i = -1; i <= 1; i++) {
			ivec2 q = me + ivec2(i, j) * jump;
			if (q.x < 0 || q.y < 0 || q.x >= int(resolution.x) || q.y >= int(resolution.y)) {
				continue;
			}
			ivec2 s;
			if (seedAt(vec2(q) + 0.5, s)) {
				float dd = dist(vec2(s - me));
				if (dd < bestD) {
					bestD = dd;
					best = s;
					found = true;
				}
			}
		}
	}
	if (!found) {
		return vec4(0.0);
	}
	ivec2 v = best + 1;
	return vec4(float(v.x >> 8), float(v.x & 255), float(v.y >> 8), float(v.y & 255)) / 255.0;
}
