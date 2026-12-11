--[[
	renderer/gl/capture.luau - the OpenGL backend's screenshot canvas and pixel readback. The request / owner marks / layer logic is capture.luau's, shared with the Vulkan renderer.
]]

const glapi = require("./glapi")
const GL = glapi.C

-- The Renderer methods this file provides; init.luau installs them on the Renderer class.
const methods: any = {}

-- Makes the canvas of a screenshot (the same kind of target as an effect layer, with a depth texture of its own size), runs fn(canvas) and frees it again.
function methods:_withCaptureCanvas(cw: number, ch: number, fn: (any) -> any): any
	self:waitIdle()
	const depth = self:_makeTexture(cw, ch, GL.DEPTH_COMPONENT32F, GL.DEPTH_COMPONENT, GL.FLOAT, nil)
	const canvas = self:_newTarget(cw, ch, { transferSrc = true, depthView = depth })
	const ok, res = pcall(fn, canvas)
	self.targetW, self.targetH = nil, nil
	self:waitIdle()
	self:_destroyTarget(canvas)
	self:_deleteTexture(depth)
	if not ok then
		error(res, 0)
	end
	return res
end

-- Replays `list` into the canvas (cw x ch pixels) and returns the pixels of the rectangle x, y, w, h as the GPU wrote them (premultiplied, RGBA order, top row first).
function methods:_captureRender(canvas: any, cw: number, ch: number, list: { any }, x: number, y: number, w: number, h: number): buffer
	const gl = self.gl
	self:_uploadUniforms() -- (the sizes of the ambient occlusion image in the sun block entries were rewritten for the canvas)
	self.ring.head = 0
	self:_beginTarget(canvas.fbLayer, cw, ch, true, true) -- clears to transparent + depth 1
	self.targetW, self.targetH = cw, ch
	self:_replay(nil, list)
	self.targetW, self.targetH = nil, nil
	const raw = buffer.create(w * h * 4)
	gl.glBindFramebuffer(GL.FRAMEBUFFER, canvas.fbLayer)
	self.st.fbo = canvas.fbLayer
	gl.glReadBuffer(GL.COLOR_ATTACHMENT0)
	gl.glReadPixels(x, y, w, h, GL.RGBA, GL.UNSIGNED_BYTE, raw)
	return raw
end

return {
	methods = methods,
}
