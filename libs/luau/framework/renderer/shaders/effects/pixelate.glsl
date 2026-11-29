// Pixelate / mosaic with an optional blur between the blocks ("pixel blur"): the picture is cut into square blocks of `size` pixels and every block gets one colour.
// softness 0 = hard blocks (the classic pixelation); raising it lets the colours of neighbouring blocks flow into each other (blocky, but smooth, like a very low
// resolution picture scaled up with a filter). samples > 1 makes every block the AVERAGE of its pixels instead of its centre pixel (no shimmering of thin lines while moving).
// Blocks start at the top left corner of the window. Example: shaders = { ["pixelate.glsl"] = { size = 12, softness = 0.5, samples = 2 } }
#pragma setting float size 8.0          // block width in pixels (1 or less = no change)
#pragma setting float aspect 1.0        // block height / block width (2 = tall blocks)
#pragma setting float softness 0.0      // 0 = hard blocks .. 1 = the blocks blend smoothly into each other
#pragma setting int samples 1           // reads per block side, 1..3: 1 = the block's centre, 2 = 4 reads, 3 = 9 reads (average of the block)
#pragma setting float amount 1.0        // 1 = fully pixelated, 0 = the original picture

vec2 cellSize() {
	return vec2(max(size, 1.0), max(size * aspect, 1.0));
}

// the colour of block `b` (its index counted in blocks from the top left); premultiplied colours are averaged, which is the right way to average them
vec4 blockColor(vec2 b) {
	int n = clamp(samples, 1, 3);
	vec2 cell = cellSize();
	vec4 sum = vec4(0.0);
	for (int j = 0; j < 3; j++) {
		if (j >= n) {
			break;
		}
		for (int i = 0; i < 3; i++) {
			if (i >= n) {
				break;
			}
			vec2 o = (vec2(float(i), float(j)) + 0.5) / float(n);   // the reads sit on a grid inside the block
			sum += source((b + o) * cell * pixelSize);
		}
	}
	return sum / float(n * n);
}

vec4 effect(vec2 uv) {
	vec4 orig = source(uv);
	float k = clamp(amount, 0.0, 1.0);
	if (k <= 0.0 || (size <= 1.0 && aspect * size <= 1.0)) {
		return orig;
	}
	vec2 g = uv * resolution / cellSize();                         // position counted in blocks
	vec4 c;
	if (softness <= 0.001) {
		c = blockColor(floor(g));
	} else {
		// between the centres of four blocks: blend them, the sharper the lower the softness (an S curve that is flat over the middle of each block)
		vec2 h = g - 0.5;
		vec2 b0 = floor(h);
		float e = max(clamp(softness, 0.0, 1.0) * 0.5, 0.001);
		vec2 t = smoothstep(vec2(0.5 - e), vec2(0.5 + e), fract(h));
		vec4 top = mix(blockColor(b0), blockColor(b0 + vec2(1.0, 0.0)), t.x);
		vec4 bottom = mix(blockColor(b0 + vec2(0.0, 1.0)), blockColor(b0 + vec2(1.0, 1.0)), t.x);
		c = mix(top, bottom, t.y);
	}
	return mix(orig, c, k);
}
