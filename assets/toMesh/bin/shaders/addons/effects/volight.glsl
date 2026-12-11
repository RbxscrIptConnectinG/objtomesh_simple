// Volumetric light (sun shafts), made by Renderer:drawVolumetric; not meant to be used as a normal `shaders` effect. Screen space "god rays": every pixel looks along the
// line towards the sun's place on the screen (the part of that line inside the view) and adds up the open sky it sees there (weighted by the ANGLE between that sky and
// the sun, so a sun outside the picture works too, and faded along the way), so the light
// seems to stream through gaps in the models (windows, tree tops, between buildings) and through the air in front of them. The air in front of a pixel scales the result
// (thick air = bright shafts, a model right in front of the camera gets little), so the shafts grow with the distance.
// source() is the depth image drawn by ao_depth.frag (24 bit view space depth in rgb, alpha 1 = a model is here, alpha 0 = open sky). The output is added to the picture
// (premultiplied with alpha 0).
#pragma setting vec4 view 0 0 1 1       // the view in window pixels: x, y, width, height (of this pass's image)
#pragma setting vec2 tanHalf 1 1        // tan(fov / 2) across and along the view
#pragma setting float zRange 1000       // the range the depth was written with (ao_depth.frag)
#pragma setting vec3 sunView 0 0 1      // direction to the sun in view space: right, DOWN, forward
#pragma setting vec3 tint 1 1 1         // colour of the shafts (the sun's colour already times the intensity)
#pragma setting float scatter 1.0       // 0..: brightness of the air in the sun's glare
#pragma setting int count 32            // samples along the ray, 4..64
#pragma setting float reach 0.9         // 0..1: how much of the way to the sun the ray covers
#pragma setting float decay 0.95        // 0..1: each step along the ray counts a little less
#pragma setting float spread 40         // degrees: the angle from the sun at which the sky's share has fallen to a third
#pragma setting float density 0.08      // thickness of the air per world unit
#pragma setting float maxDistance 60    // the air is not counted beyond this distance (also what open sky counts as)

vec4 effect(vec2 uv) {
	float sz = sunView.z;
	if (sz < 0.02) {
		return vec4(0.0);                                        // the sun is behind the camera (or at the edge of the view direction)
	}
	vec2 pix = uv * resolution;
	vec2 sunNdc = sunView.xy / (sz * tanHalf);
	vec2 sunPix = view.xy + (sunNdc * 0.5 + 0.5) * view.zw;     // may be far outside the view
	float facing = smoothstep(0.0, 0.2, sz);                     // fades while the sun turns away from the view direction
	vec3 sunDir = normalize(sunView);

	vec4 c = source((floor(pix) + 0.5) * pixelSize);
	float z = zRange;
	if (c.a > 0.5) {
		vec3 b = floor(c.rgb * 255.0 + 0.5);
		z = (b.r * 65536.0 + b.g * 256.0 + b.b) / 16777215.0 * zRange;
	}
	float air = 1.0 - exp(-density * min(z, maxDistance));

	// the ray: from this pixel towards the sun, cut where it leaves the view
	vec2 toSun = sunPix - pix;
	float dist = length(toSun);
	if (dist < 1.0) {
		return vec4(0.0);
	}
	vec2 dir = toSun / dist;
	float tx = dir.x > 0.0 ? (view.x + view.z - pix.x) / dir.x : (dir.x < 0.0 ? (view.x - pix.x) / dir.x : 1e9);
	float ty = dir.y > 0.0 ? (view.y + view.w - pix.y) / dir.y : (dir.y < 0.0 ? (view.y - pix.y) / dir.y : 1e9);
	float len = min(dist, max(min(tx, ty), 0.0)) * clamp(reach, 0.0, 1.0);

	int cnt = clamp(count, 4, 64);
	float stepLen = len / float(cnt);
	float jitter = fract(52.9829189 * fract(dot(floor(pix), vec2(0.06711056, 0.00583715))));   // hides the banding of few samples
	float angle = max(radians(spread), 1e-3);
	float w = 1.0;
	float lit = 0.0;
	float total = 0.0;
	for (int i = 0; i < 64; i++) {
		if (i >= cnt) {
			break;
		}
		vec2 p = pix + dir * (stepLen * (float(i) + jitter));
		float sky = 1.0 - source(p * pixelSize).a;
		vec2 ndc = (p - view.xy) / view.zw * 2.0 - 1.0;
		float cosA = dot(normalize(vec3(ndc * tanHalf, 1.0)), sunDir);
		float theta = acos(clamp(cosA, -1.0, 1.0));
		lit += sky * exp(-theta / angle) * w;
		total += w;
		w *= decay;
	}
	lit /= max(total, 1e-4);
	return vec4(tint * (scatter * lit * air * facing), 0.0);
}
