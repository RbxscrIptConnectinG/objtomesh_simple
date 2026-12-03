--[[
	configs/renderer.luau - Fixed sizes and default limits of the renderer. Used by the files in renderer/.
	The strides must match the vertex input state in renderer/pipelines.luau and the shaders in libs/luau/framework/renderer/shaders/.
]]

return {
	FRAMES = 2, -- frames in flight
	UI_STRIDE = 20, -- bytes per UI vertex: x y u v (f32) + rgba (u8x4)
	MODEL_STRIDE = 48, -- bytes per model vertex: position (3) + normal (3) + uv (2), all f32, then 4 bone numbers (u8) and 4 bone weights (u8, 0..255); both zero without a skeleton, then the lightmap uv (2 x f32, zero unless the model was made by createLightmappedModel)
	SKIN_MAX_BONES = 128, -- bones of one skeleton (the palette of a skinned draw: 3 vec4 per bone, shaders/skin.glsl)
	SKIN_BLOCK_SIZE = 6144, -- bytes of one palette entry: SKIN_MAX_BONES * 48
	SKIN_ENTRY_STRIDE = 6144, -- bytes between two entries (a multiple of 256, the largest minUniformBufferOffsetAlignment the spec allows)
	SKIN_DRAWS = 256, -- per frame: skinned poses that can be drawn (one entry each, shared by every pass that draws the pose); further ones are drawn in the bind pose
	MAX_TEXTURES = 512, -- size of the descriptor pool: textures alive at the same time
	SHADOW_DRAWS = 2048, -- per frame: lit draws that carry sun / shadow data (one uniform entry each); further draws fall back to the old lighting
	SHADOW_ENTRY_STRIDE = 256, -- bytes between two entries (256 is the largest minUniformBufferOffsetAlignment the spec allows)
	SHADOW_BLOCK_SIZE = 240, -- bytes of one entry the shaders read (shaders/shadow.glsl)
	SHADOW_MAX_CONTEXTS = 32, -- shadow contexts (one per scene with a sun) alive at the same time
	SHADOW_DEFAULT_SIZE = 2048, -- default resolution (pixels per side) of the dynamic shadow map and of a baked one
	MAX_VERTICES = 65536, -- default per-frame UI vertex capacity (Options.maxVertices), about 10k quads
}
