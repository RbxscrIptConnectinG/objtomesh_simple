--!strict
--[[
	scene/render.luau - draws a World (or a plain table scene) into a pixel rect of the renderer. Called by the ViewportFrame element.

	Drawing order: models without shaders share one depth buffer and occlude each other (transparent ones are drawn last, far to near).
	Models WITH shaders are rendered in their own layer after those, far to near, so they are not occluded by (and do not occlude) the others.
	Lighting is per model and ignores non-uniform scaling of the normals (use a uniform size when it matters).
]]

local Camera = require("./entities/camera")
local Light = require("./entities/light")
local Model = require("./entities/model")
local Matrix = require("./matrix")

-- Callbacks the UI hands to render(): they know how to resolve textures, interpolation names and so on.
export type RenderHooks = {
	texture: (value: any) -> any,
	interpolation: (value: any) -> number,
	method: (value: any) -> string,
	highlight: (value: any) -> any,
	material: (object: any, camera: { number }) -> any, -- maps / values of one model -> material table of drawModel (nil = none)
	defaultInterpolation: number,
}

type DrawItem = {
	source: any, -- the model table (Model or plain table); also the key of its layer history
	model: Model.Model,
	mvp: Matrix.Matrix,
	light: { number },
	camera: { number }, -- camera position in the model's space (for specular)
	color: { number },
	alpha: number,
	depth: number, -- distance along the camera's look direction
	effects: { any }?,
}

local module = {}

--[[
	Draws `sc` (a World or a plain table { camera =, light =, objects = }) into the pixel rect (x, y, w, h) with renderer:drawModel / beginLayer.
	hooks: see RenderHooks. Returns the number of models drawn.
]]
function module.render(renderer: any, sc: any, x: number, y: number, w: number, h: number, hooks: RenderHooks): number
	if w <= 0 or h <= 0 then
		return 0
	end
	local camera = Camera.from(sc.camera)
	local light = Light.from(sc.light)
	local aspect = w / math.max(h, 1)
	local viewProj = camera:viewProjection(aspect)
	local camCf = camera.cframe
	local camPos, camLook = camCf.Position, camCf.LookVector
	local lightDir = light:worldDirection(camCf)

	local plain: { DrawItem } = {}
	local blended: { DrawItem } = {}
	local layered: { DrawItem } = {}
	local objects: { any } = sc.objects or {}
	for _, source in objects do
		local obj = Model.from(source) -- a Model is used as it is; a plain table is read into a temporary one
		if obj.visible and obj.model ~= nil then
			local cf = obj.cframe
			local objLight = cf:VectorToObjectSpace(lightDir)
			local camLocal = obj:toModelSpace(camPos)
			local color = obj.color
			local alpha = obj:getAlpha()
			local item: DrawItem = {
				source = source,
				model = obj,
				mvp = Matrix.mul(viewProj, obj:getMatrix()),
				light = { objLight.x, objLight.y, objLight.z },
				camera = { camLocal.x, camLocal.y, camLocal.z },
				color = { color[1], color[2], color[3], alpha },
				alpha = alpha,
				depth = vector.dot(cf.Position - camPos, camLook),
				effects = nil,
			}
			if obj.shaders ~= nil then
				local list = renderer:effectsFor(obj.shaders)
				if #list > 0 then
					item.effects = list
				end
			end
			if item.effects ~= nil then
				table.insert(layered, item)
			elseif alpha < 1 then
				table.insert(blended, item)
			else
				table.insert(plain, item)
			end
		end
	end

	local function farToNear(a: DrawItem, b: DrawItem): boolean
		return a.depth > b.depth
	end
	table.sort(blended, farToNear)
	table.sort(layered, farToNear)

	local drawn = 0
	-- clear mode: the first model clears depth + stencil of the view, later ones keep the depth (so they occlude each other);
	-- a model with a highlight needs a clean stencil
	local function draw(item: DrawItem, first: boolean)
		local obj = item.model
		local texture = hooks.texture(obj.texture)
		local interp = if obj.interpolation ~= nil then hooks.interpolation(obj.interpolation) else hooks.defaultInterpolation
		local highlight = hooks.highlight(obj.highlight)
		local clear = if first then "all" elseif highlight ~= nil then "stencil" else "none"
		renderer:drawModel(
			obj.model, x, y, w, h, item.mvp, item.light, item.color, texture, obj.doubleSided,
			interp, hooks.method(obj.transparencyMethod), highlight, clear, hooks.material(item.source, item.camera)
		)
		drawn += 1
	end

	local first = true
	for _, item in plain do
		draw(item, first)
		first = false
	end
	for _, item in blended do
		draw(item, first)
		first = false
	end
	for _, item in layered do
		renderer:beginLayer({ x, y, w, h }, item.effects, item.source) -- a fresh layer has a fresh depth buffer
		draw(item, true)
		renderer:endLayer()
	end
	return drawn
end

return module
