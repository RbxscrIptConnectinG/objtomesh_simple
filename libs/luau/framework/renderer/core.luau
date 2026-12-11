--[[
	renderer/core.luau - The Options type and small helpers shared by the renderer files (the constants live in configs/renderer.luau).
]]

export type Options = {
	renderAPI: ("vulkan" | "openGL")?, -- default "vulkan". "openGL" = the OpenGL backend (renderer/gl): OpenGL 3.3 core or newer, the window needs an OpenGL context (ui.createApp does it); the shaders must be GLSL text
	glVersion: { number }?, -- openGL: the context version { major, minor } the window was made with (default { 3, 3 }); only decides the GLSL version of the shaders
	validation: boolean?, -- enable VK_LAYER_KHRONOS_validation (needs the layer installed)
	libraryPath: string?, -- explicit path to the Vulkan loader
	appName: string?,
	clearColor: { number }?, -- {r, g, b, a}
	transparent: boolean?, -- present with premultiplied alpha so the window is see-through where nothing is drawn (clear colour defaults to 0,0,0,0); needs a window created with transparent = true and a driver that offers it: check renderer.transparentActive
	maxVertices: number?, -- per-frame UI vertex capacity (default 65536 = ~10k quads)
	effectDir: string?, -- extra folder searched for effect shaders (`shaders` / `viewShaders` props); "libs/luau/framework/renderer/shaders/effects" is always searched
	embedMode: boolean?, -- true = the shaders come only from `shadersBuffers` (GLSL text or SPIR-V): no shader folder is read, no .spv cache is written, effect files are found by name in `shadersBuffers`
	shadersBuffers: { [string]: any }?, -- embedMode: { uiVert = buffer, uiFrag, uiFragDither, modelVert, modelFrag, modelFragDither, shadowVert, shadowFrag, highlightVert, highlightFrag, aoDepthFrag, fxVert, fxComposite (all required) } + any other file by its name: { ["material.glsl"] = buffer, ["ssao.glsl"] = buffer, ... }
	shaders: any?, -- "folder" (default: "libs/luau/framework/renderer/shaders") | { uiVert/uiFrag/modelVert/modelFrag/modelFragDither/uiFragDither = "file.vert|.frag|.spv" | SPIR-V buffer } | { libraryPath = shaderc library path, shaders = either of the former }
}

const function packColor(r: number, g: number, b: number, a: number): number
	const function c(v: number): number
		return math.floor(math.clamp(v, 0, 1) * 255 + 0.5)
	end
	return c(r) + c(g) * 256 + c(b) * 65536 + c(a) * 16777216
end

return {
	packColor = packColor,
}
