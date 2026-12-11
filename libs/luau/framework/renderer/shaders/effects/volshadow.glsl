// Volumetric light (light rays), made by Renderer:drawVolumetric; not meant to be used as a normal `shaders` effect. A real ray march: for every pixel the view ray from the
// camera to the surface it sees (or `maxDistance` in open sky) is stepped through, every step asks the sun's shadow maps (the dynamic map and the baked one, like the model
// shaders do) whether the sun reaches that point of the air, and the lit steps add light, thinned by the air in front of them (Beer-Lambert) and bent by a Henyey-Greenstein
// phase function (looking towards the sun is bright, away from it faint). So the light shows only where the sun really gets through: shafts through windows and gaps in
// roofs and trees, dark air in the shadow of a house, and they follow dynamic shadows too.
// source() is the depth image drawn by ao_depth.frag (24 bit view space depth in rgb, alpha 1 = a model is here, alpha 0 = open sky). The output is added to the picture
// (premultiplied with alpha 0). sh.dyn / sh.baked take a point in VIEW space (x right, y DOWN, z forward) to the clip space of the maps.
#pragma shadow
#pragma setting vec4 view 0 0 1 1       // the view in window pixels: x, y, width, height (of this pass's image)
#pragma setting vec2 tanHalf 1 1        // tan(fov / 2) across and along the view
#pragma setting float zRange 1000       // the range the depth was written with (ao_depth.frag)
#pragma setting vec3 sunView 0 0 1      // direction to the sun in view space: right, DOWN, forward
#pragma setting float anisotropy 0.5    // -0.95..0.95: > 0 = brighter towards the sun
#pragma setting vec3 tint 1 1 1         // colour of the light (the sun's colour already times the intensity)
#pragma setting float scatter 1.0       // brightness of the air
#pragma setting int count 32            // steps along the ray, 4..64
#pragma setting float density 0.08      // thickness of the air per world unit
#pragma setting float maxDistance 60    // the ray is not followed beyond this distance (also what open sky counts as)

// variance shadow map lookup, the same as shaders/material.glsl: 1 = the sun reaches the point, 0 = in shadow; outside a map counts as lit
float occluded(vec3 m, float depth, float bias) {
	float cover = clamp(m.x, 0.0, 1.0);
	if (cover < 1e-4) return 0.0;
	float mean = m.y / m.x;
	float x = depth - bias - mean;
	if (x <= 0.0) return 0.0;
	float variance = max(m.z / m.x - mean * mean, 0.0);
	float e = 0.5 * max(bias, 1e-5);
	return cover * x * x / (x * x + variance + e * e);
}

float lit(sampler2D map, vec4 clip, float bias) {
	vec3 p = clip.xyz / clip.w;
	vec2 uv = p.xy * 0.5 + 0.5;
	if (clip.w <= 0.0 || uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0 || p.z > 1.0) return 1.0;
	return 1.0 - occluded(texture(map, uv).rgb, p.z, bias);
}

vec4 effect(vec2 uv) {
	int flags = int(sh.params.x + 0.5);
	if ((flags & 3) == 0) {
		return vec4(0.0);                                        // no shadow maps (no shadows, or no sun): no light rays either
	}
	vec2 pix = uv * resolution;
	vec4 c = source((floor(pix) + 0.5) * pixelSize);
	float z = zRange;
	if (c.a > 0.5) {
		vec3 b = floor(c.rgb * 255.0 + 0.5);
		z = (b.r * 65536.0 + b.g * 256.0 + b.b) / 16777215.0 * zRange;
	}
	vec2 ndc = (pix - view.xy) / view.zw * 2.0 - 1.0;
	vec3 ray = vec3(ndc * tanHalf, 1.0);
	float rl = length(ray);
	vec3 dir = ray / rl;
	float len = min(z * rl, maxDistance);                       // along the ray, to the surface (or as far as we look)

	int cnt = clamp(count, 4, 64);
	float stepLen = len / float(cnt);
	float jitter = fract(52.9829189 * fract(dot(floor(pix), vec2(0.06711056, 0.00583715))));   // hides the banding of few steps
	float strength = sh.sunColor.a;
	float sum = 0.0;
	for (int i = 0; i < 64; i++) {
		if (i >= cnt) {
			break;
		}
		float t = stepLen * (float(i) + jitter);
		vec4 p = vec4(dir * t, 1.0);
		float v = 1.0;
		if ((flags & 1) != 0) v = min(v, lit(shadowDynTex, sh.dyn * p, sh.params.y));
		if ((flags & 2) != 0) v = min(v, lit(shadowBakedTex, sh.baked * p, sh.params2.z));
		sum += mix(1.0, v, strength) * exp(-density * t);       // the light that reaches the camera from this step
	}
	float inscatter = sum * stepLen * density;
	float g = clamp(anisotropy, -0.95, 0.95);
	float cosT = dot(dir, normalize(sunView));
	float phase = 0.5 * (1.0 - g * g) / pow(max(1.0 + g * g - 2.0 * g * cosT, 1e-3), 1.5);
	return vec4(tint * (scatter * inscatter * phase), 0.0);
}
