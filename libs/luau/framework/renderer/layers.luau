--[[
	renderer/layers.luau - Effect layers (shaders / viewShaders), command replay and endFrame.
]]

const vk = require("./vk")
const ffi = zune.ffi
const fxLoader = require("./fx")
const C = vk.C
const clipToInts = require("./drawing").clipToInts

const rendererConfig = require("../configs/renderer")
const FRAMES = rendererConfig.FRAMES
const UI_STRIDE = rendererConfig.UI_STRIDE

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

--------------------------------------------------------------------------
-- Effect layers (shaders / viewShaders)
--------------------------------------------------------------------------

-- Everything drawn between beginLayer and endLayer goes to its own window-sized image (premultiplied alpha), the effect shaders in
-- `effects` (list from fx.build, in order) are run over it inside `rect`, and the result is drawn into the picture at the same
-- place in the draw order. key: any table that identifies the element (keeps the previous-frame image of the effects).
-- Returns the layer's node (drawOcclusion marks one `hidden`: it is only an image the model shaders read, it is not drawn into the picture).
function methods:beginLayer(rect: { number }, effects: { any }, key: any): any
	const node = { kind = "layer", rect = rect, effects = effects, key = key, clip = self.clip, children = {}, hidden = false }
	table.insert(self.cmds, node)
	table.insert(self.layerStack, self.cmds)
	self.cmds = node.children
	self.cur = nil
	return node
end

function methods:endLayer()
	const parent = table.remove(self.layerStack)
	if parent then
		self.cmds = parent
	end
	self.cur = nil
end

-- Parses a `shaders` / `viewShaders` table into the ordered effect list for beginLayer (empty list = nothing to do).
function methods:effectsFor(shaders: any): { any }
	return fxLoader.build(self, shaders)
end

-- Called by the UI once per frame: feeds the `time`, `dt`, `mouse` and `frame` of the effect shaders.
function methods:setEffectInput(dt: number, mouseX: number?, mouseY: number?)
	self.fxTime += dt
	self.fxDt = dt
	self.fxFrame += 1
	self.fxMouse = { mouseX or 0, mouseY or 0 }
end

function methods:_newTarget(): any
	const W, H = self.width, self.height
	const img = self:_makeImage(W, H, self.format, C.IMAGE_COLOR_ATTACHMENT + C.IMAGE_SAMPLED, C.MEM_DEVICE_LOCAL)
	const view = self:_makeView(img.image, self.format, C.ASPECT_COLOR)
	const fbLayer, fbFx = ffi.scope(function(a)
		const layer = self:_create("vkCreateFramebuffer", vk.new("VkFramebufferCreateInfo", {
			sType = C.ST_FRAMEBUFFER_CREATE_INFO, renderPass = self.layerPass, attachmentCount = 2,
			pAttachments = vk.ptrArray({ view, self.sc.depthView }, a), width = W, height = H, layers = 1,
		}, a))
		const fx = self:_create("vkCreateFramebuffer", vk.new("VkFramebufferCreateInfo", {
			sType = C.ST_FRAMEBUFFER_CREATE_INFO, renderPass = self.fxPass, attachmentCount = 1,
			pAttachments = vk.ptrArray({ view }, a), width = W, height = H, layers = 1,
		}, a))
		return layer, fx
	end)
	const t = { image = img, view = view, fbLayer = fbLayer, fbFx = fbFx, set = self:_makeSet(view, self.sampler) }
	self.fxAll[t] = true
	return t
end

function methods:_destroyTarget(t: any)
	const L, dev = self.L, self.dev
	ffi.scope(function(a)
		L.vkFreeDescriptorSets(dev, self.descPool, 1, vk.ptrArray({ t.set }, a))
	end)
	L.vkDestroyFramebuffer(dev, t.fbLayer, nil)
	L.vkDestroyFramebuffer(dev, t.fbFx, nil)
	L.vkDestroyImageView(dev, t.view, nil)
	L.vkDestroyImage(dev, t.image.image, nil)
	L.vkFreeMemory(dev, t.image.memory, nil)
	self.fxAll[t] = nil
end

-- Callers make sure the GPU is idle (swapchain rebuild, destroy).
function methods:_destroyFxTargets()
	for t in self.fxAll do
		self:_destroyTarget(t)
	end
	table.clear(self.fxFree)
	table.clear(self.fxHistory)
end

function methods:_acquireTarget(): any
	return table.remove(self.fxFree) or self:_newTarget()
end

function methods:_releaseTarget(t: any)
	table.insert(self.fxFree, t)
end

-- Per element and effect: two images (this frame's output / last frame's output), cleared to transparent when created.
function methods:_history(key: any, index: number, path: string): any
	local h = self.fxHistory[key]
	if not h then
		h = { entries = {}, used = 0 }
		self.fxHistory[key] = h
	end
	h.used = self.fxFrameNo
	const id = `{index}:{path}`
	local e = h.entries[id]
	if not e then
		e = { t = { self:_newTarget(), self:_newTarget() }, cur = 1 }
		h.entries[id] = e
		const L = self.L
		self:_oneTime(function(cb)
			for _, t in e.t do
				self:_beginPass(cb, self.fxPass, t.fbFx, 1)
				L.vkCmdEndRenderPass(cb)
			end
		end)
	end
	return e
end

-- History of elements that were not drawn for a while is freed (checked every 300 frames).
function methods:_sweepHistory()
	const stale = {}
	for key, h in self.fxHistory do
		if self.fxFrameNo - h.used > 300 then
			table.insert(stale, key)
		end
	end
	if #stale == 0 then
		return
	end
	self.L.vkDeviceWaitIdle(self.dev)
	for _, key in stale do
		for _, e in self.fxHistory[key].entries do
			for _, t in e.t do
				self:_destroyTarget(t)
			end
		end
		self.fxHistory[key] = nil
	end
end

function methods:_beginPass(cb: any, pass: any, framebuffer: any, clearCount: number)
	vk.set(self.rpBeginAux, "VkRenderPassBeginInfo", {
		renderPass = pass, framebuffer = framebuffer, width = self.width, height = self.height,
		clearValueCount = clearCount, pClearValues = self.layerClear,
	})
	self.L.vkCmdBeginRenderPass(cb, self.rpBeginAux, 0)
	self:_setViewport(cb, 0, 0, self.width, self.height)
	self:_setScissor(cb, 0, 0, self.width, self.height)
end

-- Renders one layer (its children were prepared first) and runs its effect chain; node.result is the image to draw.
function methods:_renderLayer(cb: any, node: any)
	const L, W, H = self.L, self.width, self.height
	const r, c = node.rect, node.clip
	const x0, y0 = math.max(r[1], c[1]), math.max(r[2], c[2])
	const x1, y1 = math.min(r[1] + r[3], c[1] + c[3]), math.min(r[2] + r[4], c[2] + c[4])
	const sx, sy, sw, sh = clipToInts({ x0, y0, math.max(0, x1 - x0), math.max(0, y1 - y0) }, W, H)
	if sw <= 0 or sh <= 0 then
		return
	end
	node.scissor = { sx, sy, sw, sh }

	const layer = self:_acquireTarget()
	self:_beginPass(cb, self.layerPass, layer.fbLayer, 2)
	self:_replay(cb, node.children)
	L.vkCmdEndRenderPass(cb)
	for _, child in node.children do -- their pictures have been consumed
		if child.kind == "layer" and child.pooled then
			child.pooled = false
			self:_releaseTarget(child.result)
		end
	end

	local src, owned = layer, layer
	const pc = self.fxPC
	buffer.writef32(pc, 0, W)
	buffer.writef32(pc, 4, H)
	buffer.writef32(pc, 8, self.fxTime)
	buffer.writef32(pc, 12, self.fxDt)
	buffer.writef32(pc, 16, self.fxMouse[1])
	buffer.writef32(pc, 20, self.fxMouse[2])
	buffer.writeu32(pc, 24, self.fxFrame)
	for index, e in node.effects do
		local out, hist, prevSet
		if e.fx.usesPrevious then
			hist = self:_history(node.key, index, e.path)
			out, prevSet = hist.t[hist.cur], hist.t[3 - hist.cur].set
		else
			out, prevSet = self:_acquireTarget(), self.white.set
		end
		fxLoader.pack(pc, e.fx, e.values)
		self:_beginPass(cb, self.fxPass, out.fbFx, 1)
		self:_setScissor(cb, sx, sy, sw, sh)
		L.vkCmdBindPipeline(cb, 0, e.fx.pipeline)
		self.setArr2:writeptr(0, src.set)
		self.setArr2:writeptr(8, prevSet)
		self.setArr2:writeptr(16, layer.set) -- original(): the layer is kept until the whole chain has run
		L.vkCmdBindDescriptorSets(cb, 0, self.fxLayout, 0, 3, self.setArr2, 0, nil)
		L.vkCmdPushConstants(cb, self.fxLayout, C.SHADER_FRAGMENT, 0, fxLoader.PUSH_SIZE, pc)
		L.vkCmdDraw(cb, 3, 1, 0, 0)
		L.vkCmdEndRenderPass(cb)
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

function methods:_prepareLayers(cb: any, list: { any })
	for _, cmd in list do
		if cmd.kind == "layer" then
			self:_prepareLayers(cb, cmd.children)
			self:_renderLayer(cb, cmd)
		end
	end
end

-- Records the commands of one list into the open render pass.
function methods:_replay(cb: any, list: { any })
	const L = self.L
	const W, H = self.width, self.height
	const ui = self.uiBufs[self.frame]

	local bound: string? = nil
	local boundTex: any = nil
	local lastUiMode: number? = nil

	const function useUI(dither: boolean)
		const key = if dither then "uiDither" else "ui"
		if bound == key then
			return
		end
		bound, boundTex, lastUiMode = key, nil, nil
		L.vkCmdBindPipeline(cb, 0, if dither then self.uiPipelineDither else self.uiPipeline)
		self.pcUI:writef32(0, 2 / W)
		self.pcUI:writef32(4, 2 / H)
		L.vkCmdPushConstants(cb, self.uiLayout, C.SHADER_VERTEX, 0, 8, self.pcUI)
		self.bufArr:writeptr(0, ui.buffer)
		self.offArr:writeu64(0, 0)
		L.vkCmdBindVertexBuffers(cb, 0, 1, self.bufArr, self.offArr)
	end

	for _, cmd in list do
		const cx, cy, cw, ch = clipToInts(cmd.clip, W, H)
		if cmd.kind == "layer" then
			const s = cmd.scissor
			if cmd.result and s and not cmd.hidden then
				bound, boundTex = "composite", nil
				L.vkCmdBindPipeline(cb, 0, self.fxCompositePipeline)
				self:_setScissor(cb, s[1], s[2], s[3], s[4])
				self.setArr:writeptr(0, cmd.result.set)
				L.vkCmdBindDescriptorSets(cb, 0, self.uiLayout, 0, 1, self.setArr, 0, nil)
				L.vkCmdDraw(cb, 3, 1, 0, 0)
			end
		elseif cw > 0 and ch > 0 then
			if cmd.kind == "quads" then
				if cmd.count > 0 then
					useUI(cmd.dither)
					self:_setScissor(cb, cx, cy, cw, ch)
					const wantSet = if cmd.interp == 1 then cmd.tex:nearestSet() else cmd.tex.set
					if lastUiMode ~= cmd.interp then
						lastUiMode = cmd.interp
						buffer.writeu32(self.modeBuf :: buffer, 0, cmd.interp)
						L.vkCmdPushConstants(cb, self.uiLayout, C.SHADER_FRAGMENT, 8, 4, self.modeBuf)
					end
					if boundTex ~= wantSet then
						boundTex = wantSet
						self.setArr:writeptr(0, wantSet)
						L.vkCmdBindDescriptorSets(cb, 0, self.uiLayout, 0, 1, self.setArr, 0, nil)
					end
					L.vkCmdDraw(cb, cmd.count, 1, cmd.first, 0)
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
					L.vkCmdBindPipeline(cb, 0, pipeline)
					self:_setViewport(cb, mx, my, mw, mh)
					self:_setScissor(cb, vx0, vy0, vx1 - vx0, vy1 - vy0)
					vk.set(self.clearRect, "VkClearRect", { x = vx0, y = vy0, width = vx1 - vx0, height = vy1 - vy0 })
					if cmd.clear == nil or cmd.clear == "all" then
						L.vkCmdClearAttachments(cb, 1, self.clearAtt, 1, self.clearRect) -- reset depth (+ stencil) inside the view
					elseif cmd.clear == "stencil" and self.hasStencil then
						L.vkCmdClearAttachments(cb, 1, self.clearAttStencil, 1, self.clearRect)
					end
					L.vkCmdPushConstants(cb, self.modelLayout, C.SHADER_VERTEX, 0, 96, cmd.pc)
					if not isMask then
						const mat = cmd.material
						const white = self.white.set
						local flags = 0
						const sets = self.setArr5
						sets:writeptr(0, if cmd.interp == 1 then cmd.tex:nearestSet() else cmd.tex.set)
						sets:writeptr(8, white)
						sets:writeptr(16, white)
						sets:writeptr(24, white)
						sets:writeptr(32, white)
						const fp = self.fragPC :: buffer
						buffer.fill(fp, 0, 0)
						buffer.writeu32(fp, 0, cmd.interp)
						if mat then
							if mat.normal then
								flags += 1
								sets:writeptr(8, mat.normal.set)
								if mat.invertGreen then
									flags += 16
								end
							end
							if mat.roughness then
								flags += 2
								sets:writeptr(16, mat.roughness.set)
							end
							if mat.metalness then
								flags += 4
								sets:writeptr(24, mat.metalness.set)
							end
							if mat.occlusion then
								flags += 8
								sets:writeptr(32, mat.occlusion.set)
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
						L.vkCmdPushConstants(cb, self.modelLayout, C.SHADER_FRAGMENT, 96, 32, fp)
						L.vkCmdBindDescriptorSets(cb, 0, self.modelLayout, 0, 5, sets, 0, nil)
						self.setArr:writeptr(0, cmd.shadowSet or self.shadowNullSet) -- set 5: sun + shadows (the null set = no sun)
						self.dynOffArr:writeu32(0, cmd.shadowOffset or self:_shadowNullOffset())
						L.vkCmdBindDescriptorSets(cb, 0, self.modelLayout, 5, 1, self.setArr, 1, self.dynOffArr)
						const occ = cmd.occlusion -- set 6: the ambient occlusion image of the view (nothing yet = the white texture = no darkening)
						self.setArr:writeptr(0, if occ ~= nil and occ.result ~= nil then occ.result.set else self.white.set)
						L.vkCmdBindDescriptorSets(cb, 0, self.modelLayout, 6, 1, self.setArr, 0, nil)
					end
					self.bufArr:writeptr(0, cmd.model.buf.buffer)
					self.offArr:writeu64(0, 0)
					L.vkCmdBindVertexBuffers(cb, 0, 1, self.bufArr, self.offArr)
					L.vkCmdDraw(cb, cmd.model.vertexCount, 1, 0, 0)
					self:_setViewport(cb, 0, 0, W, H)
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
	const L = self.L
	const f = self.frame
	const cb = self.cmdBufs[f]
	const W, H = self.width, self.height
	const sc = self.sc
	const ui = self.uiBufs[f]

	for _, hook in self.preSubmit do
		hook()
	end

	if self.vcount > 0 then
		ui.mapped:write(0, self.cpu, 0, self.vcount * UI_STRIDE)
	end

	-- clear values: colour + depth(1.0, 0)
	const cv = self.clearValues
	for i = 1, 4 do
		cv:writef32((i - 1) * 4, self.clearColor[i])
	end
	cv:writef32(16, 1.0)
	cv:writeu32(20, 0)

	vk.check(L.vkResetCommandBuffer(cb, 0), "vkResetCommandBuffer")
	vk.check(L.vkBeginCommandBuffer(cb, self.beginInfo), "vkBeginCommandBuffer")
	self:_renderShadows(cb) -- shadow maps first: the model shaders of every later pass sample them
	self:_prepareLayers(cb, self.root) -- offscreen passes (innermost first) come before the main pass
	vk.set(self.rpBegin, "VkRenderPassBeginInfo", { framebuffer = sc.fbs[self.imageIndex + 1], width = W, height = H })
	L.vkCmdBeginRenderPass(cb, self.rpBegin, 0)
	self:_setViewport(cb, 0, 0, W, H)
	self:_setScissor(cb, 0, 0, W, H)

	self:_replay(cb, self.root)

	L.vkCmdEndRenderPass(cb)
	for _, cmd in self.root do
		if cmd.kind == "layer" and cmd.pooled then
			cmd.pooled = false
			self:_releaseTarget(cmd.result)
		end
	end
	vk.check(L.vkEndCommandBuffer(cb), "vkEndCommandBuffer")

	self.fxFrameNo += 1
	if self.fxFrameNo % 300 == 0 then
		self:_sweepHistory()
	end

	self.waitSemArr:writeptr(0, self.imageAvailable[f])
	self.sigSemArr:writeptr(0, sc.renderFinished[self.imageIndex + 1])
	self.cbArr:writeptr(0, cb)
	vk.check(L.vkQueueSubmit(self.queue, 1, self.submit, self.fences[f]), "vkQueueSubmit")

	self.swapArr:writeptr(0, sc.handle)
	const r = L.vkQueuePresentKHR(self.queue, self.present)
	if r == C.ERROR_OUT_OF_DATE or r == C.SUBOPTIMAL then
		self.needsRecreate = true
	else
		vk.check(r, "vkQueuePresentKHR")
	end

	self.frame = self.frame % FRAMES + 1
end

return {
	methods = methods,
}
