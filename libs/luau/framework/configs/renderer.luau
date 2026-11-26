--[[
	configs/renderer.luau - Fixed sizes and default limits of the renderer. Used by the files in renderer/.
	The strides must match the vertex input state in renderer/pipelines.luau and the shaders in libs/luau/framework/renderer/shaders/.
]]

return {
	FRAMES = 2, -- frames in flight
	UI_STRIDE = 20, -- bytes per UI vertex: x y u v (f32) + rgba (u8x4)
	MODEL_STRIDE = 32, -- bytes per model vertex: position (3) + normal (3) + uv (2), all f32
	MAX_TEXTURES = 512, -- size of the descriptor pool: textures alive at the same time
	SHADOW_DRAWS = 2048, -- per frame: lit draws that carry sun / shadow data (one uniform entry each); further draws fall back to the old lighting
	SHADOW_ENTRY_STRIDE = 256, -- bytes between two entries (256 is the largest minUniformBufferOffsetAlignment the spec allows)
	SHADOW_BLOCK_SIZE = 224, -- bytes of one entry the shaders read (shaders/shadow.glsl)
	SHADOW_MAX_CONTEXTS = 32, -- shadow contexts (one per scene with a sun) alive at the same time
	SHADOW_DEFAULT_SIZE = 2048, -- default resolution (pixels per side) of the dynamic shadow map and of a baked one
	MAX_VERTICES = 65536, -- default per-frame UI vertex capacity (Options.maxVertices), about 10k quads
}
