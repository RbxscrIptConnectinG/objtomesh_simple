--[[
	ui/matrix.luau - Hit testing, small matrix helpers and the ModelView camera / material.
]]

const normalizeName = require("./props").normalizeName

--------------------------------------------------------------------------
-- Hit testing
--------------------------------------------------------------------------

const function inside(w: any, x: number, y: number): boolean
	return x >= w.ax and y >= w.ay and x < w.ax + w.aw and y < w.ay + w.ah
end

-- (hit testing follows the render order; see GUI:_pick)

--------------------------------------------------------------------------
-- Matrices (column-major, flat 16-arrays, index = col * 4 + row + 1)
--------------------------------------------------------------------------

const function mul(a: { number }, b: { number }): { number }
	const r = table.create(16, 0)
	for c = 0, 3 do
		for row = 0, 3 do
			local s = 0
			for k = 0, 3 do
				s += a[k * 4 + row + 1] * b[c * 4 + k + 1]
			end
			r[c * 4 + row + 1] = s
		end
	end
	return r
end

const function rotY(t: number): { number }
	const c, s = math.cos(t), math.sin(t)
	return { c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, 0, 0, 0, 1 }
end

const function rotX(t: number): { number }
	const c, s = math.cos(t), math.sin(t)
	return { 1, 0, 0, 0, 0, c, s, 0, 0, -s, c, 0, 0, 0, 0, 1 }
end

const function translate(x: number, y: number, z: number): { number }
	return { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, x, y, z, 1 }
end

const function scale(s: number): { number }
	return { s, 0, 0, 0, 0, s, 0, 0, 0, 0, s, 0, 0, 0, 0, 1 }
end

-- Right-handed, depth 0..1, Y flipped for Vulkan clip space.
const function perspective(fovY: number, aspect: number, near: number, far: number): { number }
	const f = 1 / math.tan(fovY / 2)
	return {
		f / aspect, 0, 0, 0,
		0, -f, 0, 0,
		0, 0, far / (near - far), -1,
		0, 0, (far * near) / (near - far), 0,
	}
end

const LIGHT_VIEW = { 0.35, 0.6, 0.72 } -- towards the light, in view space (camera-fixed)
do
	const l = math.sqrt(LIGHT_VIEW[1] ^ 2 + LIGHT_VIEW[2] ^ 2 + LIGHT_VIEW[3] ^ 2)
	for i = 1, 3 do LIGHT_VIEW[i] /= l end
end

const function modelMatrices(view: any): ({ number }?, { number }?, { number }?)
	const model = view.model
	const aspect = math.max(view.aw / math.max(view.ah, 1), 0.01)
	const half = math.atan(math.tan(view.fov / 2) * math.min(1, aspect))
	const dist = 1.15 / math.sin(half) / view.zoom

	const rot = mul(rotX(view.pitch), rotY(view.yaw))
	const m = mul(rot, mul(scale(1 / model.radius), translate(-model.center[1], -model.center[2], -model.center[3])))
	const proj = perspective(view.fov, aspect, 0.05, dist + 4)
	const mvp = mul(proj, mul(translate(0, 0, -dist), m))

	-- light direction in object space: R^T * L  (rot columns are at 1..3, 5..7, 9..11)
	const light = {}
	for i = 0, 2 do
		light[i + 1] = rot[i * 4 + 1] * LIGHT_VIEW[1] + rot[i * 4 + 2] * LIGHT_VIEW[2] + rot[i * 4 + 3] * LIGHT_VIEW[3]
	end
	-- camera position in object space: center + radius * dist * R^T * (0, 0, 1)
	const cam = {}
	for i = 0, 2 do
		cam[i + 1] = model.center[i + 1] + model.radius * dist * rot[i * 4 + 3]
	end
	return mvp, light, cam
end

-- normalMap / roughnessMap / metalnessMap / ambientOcclusionMap (+ roughness, metalness, ambientOcclusionStrength, normalMapFormat) -> the material table of
-- renderer:drawModel, or nil when the model has none of them (it is then lit the old way)
const function buildMaterial(w: any, camera: { number }?, owner: any?): any
	const resolver = owner or w -- scene objects are plain tables: textures are resolved through the ViewportFrame
	const normal, rough, metal, occ = resolver:_resolveTex(w.normalMap), resolver:_resolveTex(w.roughnessMap), resolver:_resolveTex(w.metalnessMap), resolver:_resolveTex(w.ambientOcclusionMap)
	const force = w.roughness ~= nil or w.metalness ~= nil
	if not (normal or rough or metal or occ or force) then
		return nil
	end
	const format = normalizeName(w.normalMapFormat or "OpenGL")
	if format ~= "opengl" and format ~= "directx" then
		error(`ui: unknown normalMapFormat "{w.normalMapFormat}" (use "OpenGL" or "DirectX")`, 0)
	end
	return {
		normal = normal, roughness = rough, metalness = metal, occlusion = occ,
		roughnessValue = w.roughness, metalnessValue = w.metalness, occlusionStrength = w.ambientOcclusionStrength,
		invertGreen = format == "opengl", force = force, camera = camera,
	}
end

return {
	buildMaterial = buildMaterial,
	inside = inside,
	modelMatrices = modelMatrices,
}
