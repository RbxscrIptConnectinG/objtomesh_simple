// Ambient occlusion, step 2 of 2 (see ssao.glsl): one direction of a depth aware blur. Run twice (dir 0 = horizontal, 1 = vertical). A neighbour counts less the more
// its depth differs from the pixel's, so the darkening does not bleed over the edge of a model onto what is behind it.
// source() is the occlusion so far (red), original() the depth image of ao_depth.frag.
#pragma setting int dir 0
#pragma setting int taps 3              // blur radius in pixels, up to 4
#pragma setting float zRange 1000

float zOf(ivec2 q) {
	vec4 t = original((vec2(q) + 0.5) * pixelSize);
	if (t.a < 0.5) {
		return 0.0;
	}
	vec3 b = floor(t.rgb * 255.0 + 0.5);
	return (b.r * 65536.0 + b.g * 256.0 + b.b) / 16777215.0 * zRange;
}

vec4 effect(vec2 uv) {
	ivec2 q = ivec2(uv * resolution);
	float zc = zOf(q);
	if (zc <= 0.0) {
		return vec4(1.0);
	}
	ivec2 stepv = dir == 0 ? ivec2(1, 0) : ivec2(0, 1);
	int reach = clamp(taps, 0, 4);
	float sum = 0.0;
	float weights = 0.0;
	for (int i = -4; i <= 4; i++) {
		if (abs(i) > reach) {
			continue;
		}
		ivec2 p = q + stepv * i;
		float zp = zOf(p);
		if (zp <= 0.0) {
			continue;
		}
		float w = (1.0 - abs(float(i)) / (float(reach) + 1.0)) * exp(-abs(zp - zc) / zc * 40.0);
		sum += source((vec2(p) + 0.5) * pixelSize).r * w;
		weights += w;
	}
	float v = sum / max(weights, 1e-4);
	return vec4(v, v, v, 1.0);
}
