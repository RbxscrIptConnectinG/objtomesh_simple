--[[
	renderer/gl/replay.luau - the OpenGL backend's effect layers, command replay and endFrame (the counterparts of the Vulkan renderer's layers.luau).

	The command list the recording methods built is replayed here exactly as layers.luau replays it into a command buffer: same order, same viewports, scissors and clears.
]]

const glapi = require("./glapi")
const fxLoader = require("../fx")
const drawing = require("../drawing")
const GL = glapi.C
const clipToInts = drawing.clipToInts

const rendererConfig = require("../../configs/renderer")
const UI_STRIDE = rendererConfig.UI_STRIDE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

-- An image + framebuffers of w x h pixels (never above the window's: the layer pass shares the window-sized depth texture, which a framebuffer may be bigger than).
-- opts (screenshots, capture.luau): { depthView = a depth texture of at least w x h instead of the window's }
function methods:_newTarget(w: number, h: number, opts: { transferSrc: boolean?, depthView: any? }?): any
	const depth = if opts ~= nil and opts.depthView ~= nil then opts.depthView else self.depthTex
	const tex = self:_makeTexture(w, h, GL.RGBA8, GL.RGBA, GL.UNSIGNED_BYTE, nil)
	const t = {
		image = { image = tex },
		view = tex,
		fbLayer = self:_makeFbo(tex, depth),
		fbFx = self:_makeFbo(tex, nil),
		set = { id = tex, sampler = self.sampler },
		w = w,
		h = h,
		freed = 0,
	}
	self.fxAll[t] = true
	return t
end

function methods:_destroyTarget(t: any)
	self:_deleteFbo(t.fbLayer)
	self:_deleteFbo(t.fbFx)
	self:_deleteTexture(t.view)
	self.fxAll[t] = nil
end

-- Both images of a new history entry start transparent.
function methods:_clearHistory(targets: { any })
	for _, t in targets do
		self:_beginTarget(t.fbFx, t.w, t.h, true, false)
	end
end

-- Draws the three vertices of the full screen triangle (no vertex input).
function methods:_fullscreen()
	self:_bindVao(self.emptyVao)
	self.gl.glDrawArrays(GL.TRIANGLES, 0, 3)
end

-- Binds the sun block entry and the maps of a shadow set (the null set = no sun) for the program that is bound.
function methods:_bindShadow(set: any, offset: number)
	self:_bindShadowBlock(offset)
	self:_texSet(5, set.dyn)
	self:_texSet(6, set.baked)
end

-- Renders one layer (its children were prepared first) and runs its effect chain; node.result is the image to draw.
function methods:_renderLayer(_cb: any, node: any)
	const gl, W, H = self.gl, self.width, self.height
	const r, c = node.rect, node.clip
	const x0, y0 = math.max(r[1], c[1]), math.max(r[2], c[2])
	const x1, y1 = math.min(r[1] + r[3], c[1] + c[3]), math.min(r[2] + r[4], c[2] + c[4])
	const sx, sy, sw, sh = clipToInts({ x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0) }, W, H)
	if sw <= 0 or sh <= 0 then
		return
	end
	node.scissor = { sx, sy, sw, sh }

	-- the layer's content is drawn at its own (maybe lower) resolution: the same commands, with the viewports / scissors scaled (see _replay)
	const lw: number, lh: number = self:workSize(node.resolution)
	const layer = self:_acquireTarget(lw, lh)
	self:_beginTarget(layer.fbLayer, lw, lh, true, true)
	self.targetW, self.targetH = lw, lh
	self:_replay(nil, node.children)
	self.targetW, self.targetH = nil, nil
	for _, child in node.children do -- their pictures have been consumed
		if child.kind == "layer" and child.pooled then
			child.pooled = false
			self:_releaseTarget(child.result)
		end
	end

	local src, owned = layer, layer
	const pc = self.fxPC
	buffer.writef32(pc, 8, self.fxTime)
	buffer.writef32(pc, 12, self.fxDt)
	buffer.writeu32(pc, 24, self.fxFrame)
	for index, e in node.effects do
		-- the size this pass works at: its own `resolution`, else the layer's
		const ow: number, oh: number = self:workSize(if e.resolution ~= nil then e.resolution else node.resolution)
		const kx, ky = ow / W, oh / H
		local out, hist, prevSet
		if e.fx.usesPrevious then
			hist = self:_history(node.key, index, e.path, ow, oh)
			out, prevSet = hist.t[hist.cur], hist.t[3 - hist.cur].set
		else
			out, prevSet = self:_acquireTarget(ow, oh), self.white.set
		end
		buffer.writef32(pc, 0, ow)
		buffer.writef32(pc, 4, oh)
		const mouse: { number } = self.fxMouse
		buffer.writef32(pc, 16, mouse[1] * kx)
		buffer.writef32(pc, 20, mouse[2] * ky)
		fxLoader.pack(pc, e.fx, e.values)
		self:_beginTarget(out.fbFx, ow, oh, true, false)
		if ow == W and oh == H then
			gl.glScissor(sx, sy, sw, sh)
		else
			const qx0, qy0 = math.floor(sx * kx), math.floor(sy * ky)
			const qx1, qy1 = math.min(ow, math.ceil((sx + sw) * kx)), math.min(oh, math.ceil((sy + sh) * ky))
			gl.glScissor(qx0, qy0, math.max(0, qx1 - qx0), math.max(0, qy1 - qy0))
		end
		self:_bindPipeline(e.fx.pipeline)
		self:_texSet(0, src.set)
		self:_texSet(1, prevSet)
		self:_texSet(2, layer.set) -- original(): the layer is kept until the whole chain has run
		if e.fx.usesShadow then -- the sun and its shadow maps (the null set = no sun, nothing is lit by shadows)
			self:_bindShadow(node.shadowSet or self.shadowNullSet, node.shadowOffset or self:_shadowNullOffset())
		end
		buffer.copy(self.push, 0, pc, 0, fxLoader.PUSH_SIZE)
		self:_flushPush(e.fx.pipeline.program)
		self:_fullscreen()
		if hist then
			hist.cur = 3 - hist.cur
		end
		if owned and owned ~= layer then
			self:_releaseTarget(owned)
		end
		src, owned = out, if hist then nil else out
	end
	if src ~= layer then
		self:_releaseTarget(layer)
	end
	node.result, node.pooled = src, owned ~= nil
end

-- Draws the commands of one list into the target that is bound.
function methods:_replay(_cb: any, list: { any })
	const gl = self.gl
	const W, H = self.width, self.height
	-- the size of the image the commands are drawn into: the window's, or a layer's lower `resolution`. Positions stay in window pixels (the UI shader and the model
	-- projection map them over the whole image), only the viewports, scissors and clear rectangles have to be scaled.
	const TW, TH = self.targetW or W, self.targetH or H
	const kx, ky = TW / W, TH / H
	const scaled = TW ~= W or TH ~= H
	const push = self.push
	const function scissor(x: number, y: number, w: number, h: number)
		if not scaled then
			gl.glScissor(x, y, w, h)
			return
		end
		const x0, y0 = math.floor(x * kx), math.floor(y * ky)
		const x1, y1 = math.min(TW, math.ceil((x + w) * kx)), math.min(TH, math.ceil((y + h) * ky))
		gl.glScissor(x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0))
	end

	local bound: string? = nil
	local boundTex: any = nil
	local lastUiMode: number? = nil

	const function useUI(dither: boolean)
		const key = if dither then "uiDither" else "ui"
		if bound == key then
			return
		end
		bound, boundTex, lastUiMode = key, nil, nil
		self:_bindPipeline(if dither then self.uiPipelineDither else self.uiPipeline)
		self:_bindVao(self.uiVao)
		buffer.writef32(push, 0, 2 / W)
		buffer.writef32(push, 4, 2 / H)
	end

	for _, cmd in list do
		const cx, cy, cw, ch = clipToInts(cmd.clip, W, H)
		if cmd.kind == "layer" then
			const s = cmd.scissor
			if cmd.result and s and not cmd.hidden then
				bound, boundTex = "composite", nil
				self:_bindPipeline(self.fxCompositePipeline)
				scissor(s[1], s[2], s[3], s[4])
				self:_texSet(0, cmd.result.set)
				self:_flushPush(self.fxCompositePipeline.program)
				self:_fullscreen()
			end
		elseif cw > 0 and ch > 0 then
			if cmd.kind == "quads" then
				if cmd.count > 0 then
					useUI(cmd.dither)
					scissor(cx, cy, cw, ch)
					const wantSet = if cmd.interp == 1 then cmd.tex:nearestSet() else cmd.tex.set
					if lastUiMode ~= cmd.interp then
						lastUiMode = cmd.interp
						buffer.writeu32(push, 8, cmd.interp)
					end
					if boundTex ~= wantSet then
						boundTex = wantSet
						self:_texSet(0, wantSet)
					end
					self:_flushPush(self.pipe.program)
					gl.glDrawArrays(GL.TRIANGLES, cmd.first, cmd.count)
				end
			elseif cmd.kind == "sky" then
				const mx, my, mw, mh = cmd.rect[1], cmd.rect[2], cmd.rect[3], cmd.rect[4]
				const vx0, vy0 = math.max(cx, math.floor(mx)), math.max(cy, math.floor(my))
				const vx1, vy1 = math.min(cx + cw, math.ceil(mx + mw)), math.min(cy + ch, math.ceil(my + mh))
				if vx1 > vx0 and vy1 > vy0 then
					bound, boundTex = "sky", nil
					const pipeline = self:_skyPipeline()
					self:_bindPipeline(pipeline)
					self:_setViewport(nil, mx * kx, my * ky, mw * kx, mh * ky)
					scissor(vx0, vy0, vx1 - vx0, vy1 - vy0)
					buffer.copy(push, 0, cmd.pc, 0, 112)
					self:_texSet(0, cmd.tex.set)
					self:_flushPush(pipeline.program)
					self:_fullscreen()
					self:_setViewport(nil, 0, 0, TW, TH)
				end
			else -- model
				const mx, my, mw, mh = cmd.rect[1], cmd.rect[2], cmd.rect[3], cmd.rect[4]
				const vx0, vy0 = math.max(cx, math.floor(mx)), math.max(cy, math.floor(my))
				const vx1, vy1 = math.min(cx + cw, math.ceil(mx + mw)), math.min(cy + ch, math.ceil(my + mh))
				if vx1 > vx0 and vy1 > vy0 then
					bound, boundTex = "model", nil
					-- a model of a highlight mask (Renderer:drawHighlight) or of the depth image of the ambient occlusion (Renderer:drawOcclusion): flat data instead of colour, no textures
					const isMask = cmd.pass == "mask" or cmd.pass == "viewz"
					const pipeline = if cmd.pass == "viewz"
						then (if cmd.cull then self.aoPipelineCull else self.aoPipeline)
						elseif isMask
						then (if cmd.cull then self.hlMaskPipelineCull else self.hlMaskPipeline)
						elseif cmd.pass == "depth"
						then (if cmd.cull then self.modelPipelineDepthCull else self.modelPipelineDepth)
						elseif cmd.dither
						then (if cmd.cull then self.modelPipelineDitherCull else self.modelPipelineDither)
						else (if cmd.cull then self.modelPipelineCull else self.modelPipeline)
					self:_bindPipeline(pipeline)
					self:_setViewport(nil, mx * kx, my * ky, mw * kx, mh * ky)
					scissor(vx0, vy0, vx1 - vx0, vy1 - vy0)
					if cmd.clear == nil or cmd.clear == "all" then
						self:_depthWrite(true)
						gl.glClearDepth(1.0)
						gl.glClear(GL.DEPTH_BUFFER_BIT) -- reset depth inside the view (the scissor is the view)
					end
					buffer.copy(push, 0, cmd.pc, 0, 96)
					self:_bindSkinBlock(cmd.skinOffset or self:_skinNullOffset()) -- the bone palette of the pose (the unused entry for models without one)
					if not isMask then
						const mat = cmd.material
						const white = self.white.set
						local flags = 0
						local normal, roughness, metalness, occlusion = white, white, white, white
						const fp = self.fragPC :: buffer
						buffer.fill(fp, 0, 0)
						buffer.writeu32(fp, 0, cmd.interp)
						if mat then
							if mat.normal then
								flags += 1
								normal = mat.normal.set
								if mat.invertGreen then
									flags += 16
								end
							end
							if mat.roughness then
								flags += 2
								roughness = mat.roughness.set
							end
							if mat.metalness then
								flags += 4
								metalness = mat.metalness.set
							end
							if mat.occlusion then
								flags += 8
								occlusion = mat.occlusion.set
							end
							if mat.force then
								flags += 32
							end
							const cam = mat.camera or { 0, 0, 0 }
							buffer.writeu32(fp, 4, flags)
							buffer.writef32(fp, 8, cam[1])
							buffer.writef32(fp, 12, cam[2])
							buffer.writef32(fp, 16, cam[3])
							buffer.writef32(fp, 20, mat.roughnessValue or (if mat.roughness then 1 else 0.5))
							buffer.writef32(fp, 24, mat.metalnessValue or (if mat.metalness then 1 else 0))
							buffer.writef32(fp, 28, mat.occlusionStrength or 1)
						end
						buffer.copy(push, 96, fp, 0, 32)
						self:_texSet(0, if cmd.interp == 1 then cmd.tex:nearestSet() else cmd.tex.set)
						self:_texSet(1, normal)
						self:_texSet(2, roughness)
						self:_texSet(3, metalness)
						self:_texSet(4, occlusion)
						const shadowSet = cmd.shadowSet or self.shadowNullSet -- the sun + shadows (the null set = no sun)
						self:_bindShadow(shadowSet, cmd.shadowOffset or self:_shadowNullOffset())
						self:_texSet(7, shadowSet.lightmap)
						self:_texSet(8, shadowSet.fill)
						const occ = cmd.occlusion -- the ambient occlusion image of the view (nothing yet = the white texture = no darkening)
						self:_texSet(9, if occ ~= nil and occ.result ~= nil then occ.result.set else white)
					end
					self:_bindVao(self:_modelVao(cmd.model))
					self:_flushPush(pipeline.program)
					gl.glDrawArrays(GL.TRIANGLES, cmd.drawFirst or 0, cmd.drawCount or cmd.model.vertexCount) -- the vertices of the LOD
					self:_setViewport(nil, 0, 0, TW, TH)
				end
			end
		end
	end
end

function methods:endFrame()
	if not self.frameActive then
		return
	end
	self.frameActive = false
	self.cmds = self.root -- in case a beginLayer was left open
	table.clear(self.layerStack)
	const gl = self.gl
	const W, H = self.width, self.height

	for _, hook in self.preSubmit do
		hook()
	end

	if self.vcount > 0 then
		gl.glBindBuffer(GL.ARRAY_BUFFER, self.uiVbo)
		gl.glBufferData(GL.ARRAY_BUFFER, self.vcount * UI_STRIDE, self.cpu, GL.STREAM_DRAW) -- new storage every frame: the last frame's draws keep theirs
	end
	self:_uploadUniforms()
	self.ring.head = 0

	self:_renderShadows(nil) -- shadow maps first: the model shaders of every later pass sample them
	self:_prepareLayers(nil, self.root) -- offscreen passes (innermost first) come before the main pass
	self:_beginTarget(self.mainFbo, W, H, true, true, self.clearColor)
	self:_replay(nil, self.root)
	for _, cmd in self.root do
		if cmd.kind == "layer" and cmd.pooled then
			cmd.pooled = false
			self:_releaseTarget(cmd.result)
		end
	end

	self.fxFrameNo += 1
	if self.fxFrameNo % 300 == 0 then
		self:_sweepHistory()
	end

	self:_present()

	if self.capturing and self.captureReq ~= nil then
		self:_runCapture() -- a screenshot was asked for: replay this frame's commands at the asked size (capture.luau)
	end
end

return {
	methods = methods,
}
