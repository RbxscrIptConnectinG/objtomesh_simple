--[[
	configs/shaders.luau - File names of the renderer's stock shaders, looked up in the shader folder (default: libs/luau/framework/renderer/shaders).
	Used by renderer/pipelines.luau. A shader name given in the `shaders` option replaces the entry of the same name.
]]

return {
	uiVert = "ui.vert",
	uiFrag = "ui.frag",
	uiFragDither = "ui_dither.frag",
	modelVert = "model.vert",
	shadowVert = "shadow.vert",
	shadowFrag = "shadow.frag",
	modelFrag = "model.frag",
	modelFragDither = "model_dither.frag",
	highlightVert = "highlight.vert",
	highlightFrag = "highlight.frag",
	aoDepthFrag = "ao_depth.frag",
	fxVert = "fx.vert",
	fxComposite = "fx_composite.frag",
}
