local RBXM = require("@pkgs/RBXM")
local CFrame = require("@applibs/cframe")

return function(mesh)
	local test = CFrame.new(1, 1, 1)

	local RBXM_BONES = {}
	local RBXM_BONES_COORD = {}
	if mesh:read():bones() and #mesh:read():bones() > 0 then
		local rawBones = mesh:read():bones()
		for index, bone in ipairs(rawBones) do
			local cur_bone_id = tostring(index - 1)
			local RBXM_BONE = RBXM.Tree.new("Bone", bone.name)

			local RBXM_CF = CFrame.new(bone.position[1], bone.position[2], bone.position[3], unpack(bone.rotation))

			RBXM_BONE.properties.CFrame = RBXM.Value.CFrame(RBXM_CF)

			RBXM_BONES_COORD[cur_bone_id] = { RBXM_BONE, RBXM_CF }

			if bone.parentIndex == 0xFFFF then -- bone doesn't have any parent
				table.insert(RBXM_BONES, RBXM_BONE)
			elseif RBXM_BONES_COORD[tostring(bone.parentIndex)] then
				local PARENT_BONE_TBL = RBXM_BONES_COORD[tostring(bone.parentIndex)]
				local PARENT_BONE = PARENT_BONE_TBL[1]
				local PARENT_BONE_CF = PARENT_BONE_TBL[2]
				RBXM.Tree.setParent(RBXM_BONE, PARENT_BONE)
				RBXM_BONE.properties.CFrame = RBXM.Value.CFrame(PARENT_BONE_CF:ToObjectSpace(RBXM_CF))
			end
		end
	else
		return
	end

	local RBXM_DOC = RBXM.newDocument(RBXM_BONES)
	return RBXM.encode(RBXM_DOC, {
		compress = true,
		fillMissing = true,
	})
end
