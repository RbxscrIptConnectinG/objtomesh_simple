// Ambient occlusion, step 1 of 2 (made by Renderer:drawOcclusion; not meant to be used as a normal `shaders` effect). Screen space ambient occlusion with a
// normal-oriented hemisphere: for every pixel a few points are placed in the hemisphere above its surface (radius `radius`), and every point that lies behind
// the depth the camera sees there counts as occluded; surfaces much further away than the radius are ignored (range check), so an object does not darken what is
// far behind it. The result is noisy on purpose (every pixel rotates the sample pattern differently) and ssao_blur.glsl smooths it, using the depth to keep edges.
// original() is the depth image drawn by ao_depth.frag (24 bit view space depth in rgb, alpha 1 = a model is here); the output is the visibility 0..1 in red.
#pragma setting vec4 view 0 0 1 1       // the view in window pixels: x, y, width, height
#pragma setting vec2 tanHalf 1 1        // tan(fov / 2) across and along the view
#pragma setting float zRange 1000       // the range the depth was written with (ao_depth.frag)
#pragma setting float radius 0.5        // world units
#pragma setting float bias 0.03         // world units
#pragma setting float intensity 1.0
#pragma setting float power 1.5
#pragma setting int count 12            // samples per pixel, up to 32
#pragma setting float maxPixels 96      // the sampling disc never gets wider than this many pixels (a model right in front of the camera would read far away texels)

// view space depth of the model pixel q, 0 where no model is
float zOf(ivec2 q) {
	vec4 t = original((vec2(q) + 0.5) * pixelSize);
	if (t.a < 0.5) {
		return 0.0;
	}
	vec3 b = floor(t.rgb * 255.0 + 0.5);
	return (b.r * 65536.0 + b.g * 256.0 + b.b) / 16777215.0 * zRange;
}

// position in view space (x right, y DOWN, z forward) of the window position pix (pixel centres are at +0.5) at depth z
vec3 viewPos(vec2 pix, float z) {
	vec2 ndc = (pix - view.xy) / view.zw * 2.0 - 1.0;
	return vec3(ndc * tanHalf * z, z);
}

// surface normal from the depth of the neighbours, facing the camera. On each axis the neighbour that is closer in depth is used, so edges of models are not smeared.
vec3 normalAt(ivec2 q, float zc, vec3 pc) {
	vec2 p = vec2(q) + 0.5;
	float zl = zOf(q + ivec2(-1, 0));
	float zr = zOf(q + ivec2(1, 0));
	float zu = zOf(q + ivec2(0, -1));
	float zd = zOf(q + ivec2(0, 1));
	vec3 dx = vec3(0.0);
	vec3 dy = vec3(0.0);
	if (zr > 0.0 && (zl <= 0.0 || abs(zr - zc) < abs(zl - zc))) {
		dx = viewPos(p + vec2(1.0, 0.0), zr) - pc;
	} else if (zl > 0.0) {
		dx = pc - viewPos(p - vec2(1.0, 0.0), zl);
	}
	if (zd > 0.0 && (zu <= 0.0 || abs(zd - zc) < abs(zu - zc))) {
		dy = viewPos(p + vec2(0.0, 1.0), zd) - pc;
	} else if (zu > 0.0) {
		dy = pc - viewPos(p - vec2(0.0, 1.0), zu);
	}
	vec3 n = cross(dx, dy);
	float len = length(n);
	if (len < 1e-12) {
		return normalize(-pc);
	}
	n /= len;
	if (dot(n, pc) > 0.0) {
		n = -n;                                     // pc points away from the camera, the normal has to point back
	}
	return n;
}

vec4 effect(vec2 uv) {
	ivec2 q = ivec2(uv * resolution);
	float zc = zOf(q);
	if (zc <= 0.0) {
		return vec4(1.0);                           // no model: nothing to darken
	}
	vec3 pc = viewPos(vec2(q) + 0.5, zc);
	vec3 n = normalAt(q, zc, pc);
	vec3 up = abs(n.y) < 0.99 ? vec3(0.0, 1.0, 0.0) : vec3(1.0, 0.0, 0.0);
	vec3 tg = normalize(cross(up, n));
	vec3 bt = cross(n, tg);

	// per pixel offset of the sample sequence (interleaved gradient noise); the blur averages the pattern away
	vec2 p0 = vec2(q);
	vec2 jitter = vec2(
		fract(52.9829189 * fract(dot(p0, vec2(0.06711056, 0.00583715)))),
		fract(52.9829189 * fract(dot(p0 + vec2(41.0, 17.0), vec2(0.06711056, 0.00583715)))));

	float pxRadius = radius * (0.5 * view.w / tanHalf.y) / zc;   // the radius on the screen
	float reach = radius * min(1.0, maxPixels / max(pxRadius, 1e-4));

	int cnt = clamp(count, 1, 32);
	float occluded = 0.0;
	for (int i = 0; i < 32; i++) {
		if (i >= cnt) {
			break;
		}
		float t01 = (float(i) + 0.5) / float(cnt);
		vec2 r2 = fract(vec2(0.7548776662, 0.5698402910) * float(i + 1) + jitter);   // R2 sequence, shifted per pixel
		float phi = 6.2831853 * r2.x;
		float sinT = sqrt(r2.y);                                                      // cosine weighted hemisphere
		float cosT = sqrt(1.0 - r2.y);
		vec3 dir = tg * (cos(phi) * sinT) + bt * (sin(phi) * sinT) + n * cosT;
		vec3 sp = pc + dir * (mix(0.1, 1.0, t01 * t01) * reach);                      // more samples close to the surface
		if (sp.z < 0.01) {
			continue;
		}
		vec2 ndc = sp.xy / (sp.z * tanHalf);
		ivec2 sq = ivec2(floor(view.xy + (ndc * 0.5 + 0.5) * view.zw));
		if (sq.x < 0 || sq.y < 0 || sq.x >= int(resolution.x) || sq.y >= int(resolution.y)) {
			continue;
		}
		float zs = zOf(sq);
		if (zs <= 0.0) {
			continue;                               // open air there
		}
		if (zs < sp.z - bias) {                     // a surface is in front of the sample point
			occluded += smoothstep(0.0, 1.0, reach / max(abs(zc - zs), 1e-4));
		}
	}
	float vis = pow(clamp(1.0 - occluded / float(cnt), 0.0, 1.0), power);
	vis = clamp(1.0 - intensity * (1.0 - vis), 0.0, 1.0);
	return vec4(vis, vis, vis, 1.0);
}
