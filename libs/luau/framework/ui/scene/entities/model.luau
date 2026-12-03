--!strict
--[[
	scene/entities/model.luau - a model placed in a World (what world:addModel returns).

	const ship = Model.new(rendererModel, 1, CFrame.new(0, 0, 0), { color = { 0.9, 0.6, 0.2, 1 } })
	world:add(ship)                       -- or simply: world:addModel(rendererModel, 1, cframe, options)
	ship.cframe = ship.cframe:ToWorldSpace(CFrame.Angles(0, dt, 0))
	ship:destroy()                        -- removes it from its world

	Fields: model (a renderer:createModel result), size (vector | number), cframe, color {r,g,b,a}, transparency (0..1, overrides the
	colour alpha), texture, interpolation, doubleSided (default true), transparencyMethod ("blend" | "dither"), highlight (the table of
	ModelView.highlight), normalMap, roughnessMap, metalnessMap, ambientOcclusionMap, roughness, metalness, ambientOcclusionStrength,
	normalMapFormat, shaders (effect shaders on this model only), visible (default true), centered (move the model's centre to the origin), name,
	static (default false: the model never moves, so its shadow can be baked by world:bake(renderer); see shadows.luau), lightmap (default true: a static model takes part in
	world:bakeLightmaps, see lightmap.luau; false = it only blocks light there), castShadow (default true),
	receiveShadow (default true), pose (a Pose of the renderer model, model:newPose(): moves the bones of a skinned model, see renderer/skeleton.luau),
	lod (a number: always draw that level of detail, 0 = the best; nil = chosen by the camera distance, see environment.lodDistance).
	Model.from(table) builds a Model from a plain table with the same field names (what the scene renderer does for plain scenes).
]]

const CFrame = require("@core/cframe")
const Matrix = require("../matrix")

const ModelClass = {}
ModelClass.__index = ModelClass

export type Effects = { [string]: { [string]: any } }

-- Whatever holds the model (a World): it only has to be able to remove it, which keeps this module independent of world.luau.
export type Owner = { remove: (any, any) -> () }

export type ModelData = {
	name: string?,
	model: any,
	size: vector,
	cframe: CFrame.CFrame,
	color: { number },
	transparency: number?,
	texture: any?,
	interpolation: string?,
	doubleSided: boolean,
	transparencyMethod: string?,
	highlight: any?,
	normalMap: any?,
	roughnessMap: any?,
	metalnessMap: any?,
	ambientOcclusionMap: any?,
	roughness: number?,
	metalness: number?,
	ambientOcclusionStrength: number?,
	normalMapFormat: string?,
	shaders: Effects?,
	visible: boolean,
	centered: boolean,
	static: boolean,
	lightmap: boolean,
	castShadow: boolean,
	receiveShadow: boolean,
	pose: any?,
	lod: number?,
	world: Owner?,
}

export type Model = typeof(setmetatable({} :: ModelData, ModelClass))

export type ModelOptions = {
	name: string?,
	color: { number }?,
	transparency: number?,
	texture: any?,
	interpolation: string?,
	doubleSided: boolean?,
	transparencyMethod: string?,
	highlight: any?,
	normalMap: any?,
	roughnessMap: any?,
	metalnessMap: any?,
	ambientOcclusionMap: any?,
	roughness: number?,
	metalness: number?,
	ambientOcclusionStrength: number?,
	normalMapFormat: string?,
	shaders: Effects?,
	visible: boolean?,
	centered: boolean?,
	static: boolean?,
	lightmap: boolean?,
	castShadow: boolean?,
	receiveShadow: boolean?,
	pose: any?,
	lod: number?,
}

const DEFAULT_COLOR = { 0.8, 0.8, 0.88, 1 }

const function toSize(size: any): vector
	if typeof(size) == "vector" then
		return size :: vector
	elseif type(size) == "number" then
		return vector.create(size, size, size)
	elseif type(size) == "table" then
		const t = size :: { [any]: any }
		return vector.create(t.x or t[1] or 1, t.y or t[2] or 1, t.z or t[3] or 1)
	end
	return vector.create(1, 1, 1)
end

-- model: a Renderer model (renderer:createModel(...)); size: number (uniform) or vector; cframe: where it is (default: the origin).
function ModelClass.new(model: any, size: (vector | number)?, cframe: CFrame.CFrame?, options: ModelOptions?): Model
	const o: ModelOptions = options or {}
	const data: ModelData = {
		name = o.name,
		model = model,
		size = toSize(size),
		cframe = cframe or CFrame.identity,
		color = o.color or table.clone(DEFAULT_COLOR),
		transparency = o.transparency,
		texture = o.texture,
		interpolation = o.interpolation,
		doubleSided = if o.doubleSided == nil then true else o.doubleSided,
		transparencyMethod = o.transparencyMethod,
		highlight = o.highlight,
		normalMap = o.normalMap,
		roughnessMap = o.roughnessMap,
		metalnessMap = o.metalnessMap,
		ambientOcclusionMap = o.ambientOcclusionMap,
		roughness = o.roughness,
		metalness = o.metalness,
		ambientOcclusionStrength = o.ambientOcclusionStrength,
		normalMapFormat = o.normalMapFormat,
		shaders = o.shaders,
		visible = if o.visible == nil then true else o.visible,
		centered = o.centered == true,
		static = o.static == true,
		lightmap = o.lightmap ~= false,
		castShadow = o.castShadow ~= false,
		receiveShadow = o.receiveShadow ~= false,
		pose = o.pose,
		lod = o.lod,
		world = nil,
	}
	return setmetatable(data, ModelClass)
end

function ModelClass.isModel(value: any): boolean
	return type(value) == "table" and getmetatable(value :: any) == ModelClass
end

-- A Model, or a plain table with the same field names -> a Model (a plain table is read, never modified).
function ModelClass.from(value: any): Model
	if ModelClass.isModel(value) then
		return value :: Model
	end
	const t: { [string]: any } = if type(value) == "table" then value else {}
	local cframe: CFrame.CFrame? = nil
	if CFrame.isCFrame(t.cframe) then
		cframe = t.cframe :: CFrame.CFrame
	end
	const self = ModelClass.new(t.model, toSize(t.size), cframe, {
		name = t.name,
		color = t.color,
		transparency = t.transparency,
		texture = t.texture,
		interpolation = t.interpolation,
		doubleSided = t.doubleSided,
		transparencyMethod = t.transparencyMethod,
		highlight = t.highlight,
		normalMap = t.normalMap,
		roughnessMap = t.roughnessMap,
		metalnessMap = t.metalnessMap,
		ambientOcclusionMap = t.ambientOcclusionMap,
		roughness = t.roughness,
		metalness = t.metalness,
		ambientOcclusionStrength = t.ambientOcclusionStrength,
		normalMapFormat = t.normalMapFormat,
		shaders = t.shaders,
		visible = t.visible ~= false,
		centered = t.centered == true,
		static = t.static == true,
		lightmap = t.lightmap ~= false,
		castShadow = t.castShadow ~= false,
		receiveShadow = t.receiveShadow ~= false,
		pose = t.pose,
		lod = t.lod,
	})
	return self
end

-- Removes the model from the world it was added to.
function ModelClass.destroy(self: Model)
	const world = self.world
	if world then
		world:remove(self)
	end
end

-- Opacity 0..1: 1 - transparency when it is set, else the alpha of `color`.
function ModelClass.getAlpha(self: Model): number
	if self.transparency ~= nil then
		return 1 - math.clamp(self.transparency, 0, 1)
	end
	return self.color[4] or 1
end

-- Model -> world matrix: cframe * size (* centring).
function ModelClass.getMatrix(self: Model): Matrix.Matrix
	local m = Matrix.mul(Matrix.fromCFrame(self.cframe), Matrix.scale(self.size))
	const center = self.model and self.model.center
	if self.centered and center then
		m = Matrix.mul(m, Matrix.translate(-center[1], -center[2], -center[3]))
	end
	return m
end

-- The world-space point `position` in the model's own units (used for the specular term of the material shading).
function ModelClass.toModelSpace(self: Model, position: vector): vector
	local p = self.cframe:PointToObjectSpace(position)
	const s = self.size
	p = vector.create(p.x / (if s.x ~= 0 then s.x else 1), p.y / (if s.y ~= 0 then s.y else 1), p.z / (if s.z ~= 0 then s.z else 1))
	const center = self.model and self.model.center
	if self.centered and center then
		p += vector.create(center[1], center[2], center[3])
	end
	return p
end

return ModelClass
