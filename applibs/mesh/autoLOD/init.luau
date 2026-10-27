local sift = require("@pkgs/Sift")

local meshTypes = require("@applibs/mesh/types")

local methods = {
	QEM = require("@self/methods/QEM"),
	MC = require("@self/methods/MC"),
	ZeuxMeshOptimizer = require("@self/methods/ZeuxMeshOptimizer"),
}

methods = sift.Dictionary.map(methods, function(value, key, dictionary)
	return value, key:lower()
end)

return function(
	meshData: meshTypes.MeshData,
	autoLods: {
		method: string | "QEM" | "MC" | "ZeuxMeshOptimizer",
		levels: number,
		resolution: number,
		[any]: any,
	}?
)
	if meshData.lodOffsets then
		return meshData
	end
	if autoLods ~= nil and math.floor(autoLods.levels) > 0 and methods[string.lower(autoLods.method)] ~= nil then
		local methodOptions = sift.Dictionary.map(autoLods.methodOptions, function(value, key)
			return value, key:lower()
		end)

		local methodName = string.lower(autoLods.method)
		local levels = math.floor(autoLods.levels)
		local baseFaceCount = #meshData.faces
		local allVerts = meshData.vertices
		local allFaces = meshData.faces
		local lodOffsets: { number } = { 0, #allFaces }

		print(`generating lods... [LEVELS: {levels}] [METHOD: {autoLods.method}]`)

		for level = 1, levels do
			print(`[LV{level}] generating...`)
			local calc_div = autoLods.ratiosEnabled and autoLods.ratios[level] or autoLods.resolution ^ level

			local targetCount = math.max(autoLods.minFaces, math.floor(baseFaceCount * calc_div))
			local lodVerts, lodFaces =
				methods[methodName](meshData.vertices, meshData.faces, targetCount, methodOptions[methodName] or {})

			local base = #allVerts
			for _, v in lodVerts do
				table.insert(allVerts, v)
			end
			for _, f in lodFaces do
				table.insert(allFaces, { a = f.a + base, b = f.b + base, c = f.c + base })
			end
			table.insert(lodOffsets, #allFaces)
			print(`[LV{level}] generated!`)
		end
		return { vertices = allVerts, faces = allFaces, lodOffsets = lodOffsets }
	elseif autoLods ~= nil and math.floor(autoLods.levels) > 0 and methods[string.lower(autoLods.method)] == nil then
		print(`autoLOD method "{autoLods.method}" doesn't seem to exist yet.`)
	end
	return meshData
end
