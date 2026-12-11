--[[
	renderer/gl/glapi.luau - the OpenGL functions and constants the GL backend uses (OpenGL 3.3 core), loaded through GLFW (glfw.loadGL).

		const api = require("./glapi")
		const gl = api.load(glfw)       -- needs the context to be current
		gl.glClear(api.C.COLOR_BUFFER_BIT)

	Everything here exists in OpenGL 3.3 core (and in every later core profile), so a newer `glVersion` only changes the GLSL version the shaders are written with.
	Buffers (Luau `buffer`) and native pointers (zune.ffi) are accepted wherever the C signature wants a pointer.
]]

const ffi = zune.ffi
const T = ffi.types
const ptr, i32, u32, u8, f32, f64, i64, void = T.pointer, T.i32, T.u32, T.u8, T.float, T.double, T.i64, T.void

const C = {
	-- general
	TRUE = 1, FALSE = 0, NONE = 0, ONE = 1, ZERO = 0,
	NO_ERROR = 0,
	VENDOR = 0x1F00, RENDERER = 0x1F01, VERSION = 0x1F02, MAJOR_VERSION = 0x821B, MINOR_VERSION = 0x821C,
	-- state
	DEPTH_TEST = 0x0B71, BLEND = 0x0BE2, CULL_FACE = 0x0B44, SCISSOR_TEST = 0x0C11, POLYGON_OFFSET_FILL = 0x8037,
	LESS = 0x0201, LEQUAL = 0x0203, ALWAYS = 0x0207,
	SRC_ALPHA = 0x0302, ONE_MINUS_SRC_ALPHA = 0x0303, FUNC_ADD = 0x8006,
	BACK = 0x0405, FRONT = 0x0404, CCW = 0x0901, CW = 0x0900,
	COLOR_BUFFER_BIT = 0x4000, DEPTH_BUFFER_BIT = 0x0100, STENCIL_BUFFER_BIT = 0x0400,
	TRIANGLES = 4,
	-- limits
	MAX_TEXTURE_SIZE = 0x0D33, MAX_UNIFORM_BLOCK_SIZE = 0x8A30, UNIFORM_BUFFER_OFFSET_ALIGNMENT = 0x8A34,
	MAX_TEXTURE_IMAGE_UNITS = 0x8872, MAX_COMBINED_TEXTURE_IMAGE_UNITS = 0x8B4D,
	-- buffers
	ARRAY_BUFFER = 0x8892, UNIFORM_BUFFER = 0x8A11, STATIC_DRAW = 0x88E4, DYNAMIC_DRAW = 0x88E8, STREAM_DRAW = 0x88E0,
	-- types
	BYTE = 0x1400, UNSIGNED_BYTE = 0x1401, UNSIGNED_SHORT = 0x1403, UNSIGNED_INT = 0x1405, FLOAT = 0x1406, HALF_FLOAT = 0x140B,
	-- textures
	TEXTURE_2D = 0x0DE1, TEXTURE0 = 0x84C0,
	RGBA = 0x1908, RGB = 0x1907, RED = 0x1903, DEPTH_COMPONENT = 0x1902,
	RGBA8 = 0x8058, RGBA16F = 0x881A, RGBA32F = 0x8814,
	DEPTH_COMPONENT16 = 0x81A5, DEPTH_COMPONENT24 = 0x81A6, DEPTH_COMPONENT32F = 0x8CAC,
	NEAREST = 0x2600, LINEAR = 0x2601,
	TEXTURE_MAG_FILTER = 0x2800, TEXTURE_MIN_FILTER = 0x2801, TEXTURE_WRAP_S = 0x2802, TEXTURE_WRAP_T = 0x2803,
	TEXTURE_COMPARE_MODE = 0x884C, TEXTURE_BASE_LEVEL = 0x813C, TEXTURE_MAX_LEVEL = 0x813D,
	CLAMP_TO_EDGE = 0x812F,
	UNPACK_ALIGNMENT = 0x0CF5, PACK_ALIGNMENT = 0x0D05, UNPACK_ROW_LENGTH = 0x0CF2,
	-- shaders
	VERTEX_SHADER = 0x8B31, FRAGMENT_SHADER = 0x8B30,
	COMPILE_STATUS = 0x8B81, LINK_STATUS = 0x8B82, INFO_LOG_LENGTH = 0x8B84,
	UNIFORM_BLOCK_DATA_SIZE = 0x8A40, INVALID_INDEX = 0xFFFFFFFF,
	-- framebuffers
	FRAMEBUFFER = 0x8D40, READ_FRAMEBUFFER = 0x8CA8, DRAW_FRAMEBUFFER = 0x8CA9,
	COLOR_ATTACHMENT0 = 0x8CE0, DEPTH_ATTACHMENT = 0x8D00, FRAMEBUFFER_COMPLETE = 0x8CD5,
}

-- name -> { returns, args }
const DEFS: { [string]: any } = {
	glGetError = { u32, {} },
	glGetIntegerv = { void, { u32, ptr } },
	glGetString = { ptr, { u32 } },
	glEnable = { void, { u32 } },
	glDisable = { void, { u32 } },
	glViewport = { void, { i32, i32, i32, i32 } },
	glScissor = { void, { i32, i32, i32, i32 } },
	glClearColor = { void, { f32, f32, f32, f32 } },
	glClearDepth = { void, { f64 } },
	glClear = { void, { u32 } },
	glColorMask = { void, { u8, u8, u8, u8 } },
	glDepthMask = { void, { u8 } },
	glDepthFunc = { void, { u32 } },
	glBlendFuncSeparate = { void, { u32, u32, u32, u32 } },
	glBlendEquation = { void, { u32 } },
	glCullFace = { void, { u32 } },
	glFrontFace = { void, { u32 } },
	glPolygonOffset = { void, { f32, f32 } },
	glPixelStorei = { void, { u32, i32 } },
	glFinish = { void, {} },

	glGenBuffers = { void, { i32, ptr } },
	glDeleteBuffers = { void, { i32, ptr } },
	glBindBuffer = { void, { u32, u32 } },
	glBufferData = { void, { u32, i64, ptr, u32 } },
	glBufferSubData = { void, { u32, i64, i64, ptr } },
	glBindBufferBase = { void, { u32, u32, u32 } },
	glBindBufferRange = { void, { u32, u32, u32, i64, i64 } },

	glGenVertexArrays = { void, { i32, ptr } },
	glDeleteVertexArrays = { void, { i32, ptr } },
	glBindVertexArray = { void, { u32 } },
	glEnableVertexAttribArray = { void, { u32 } },
	glVertexAttribPointer = { void, { u32, i32, u32, u8, i32, i64 } },
	glVertexAttribIPointer = { void, { u32, i32, u32, i32, i64 } },

	glCreateShader = { u32, { u32 } },
	glShaderSource = { void, { u32, i32, ptr, ptr } },
	glCompileShader = { void, { u32 } },
	glGetShaderiv = { void, { u32, u32, ptr } },
	glGetShaderInfoLog = { void, { u32, i32, ptr, ptr } },
	glDeleteShader = { void, { u32 } },
	glCreateProgram = { u32, {} },
	glAttachShader = { void, { u32, u32 } },
	glLinkProgram = { void, { u32 } },
	glGetProgramiv = { void, { u32, u32, ptr } },
	glGetProgramInfoLog = { void, { u32, i32, ptr, ptr } },
	glUseProgram = { void, { u32 } },
	glDeleteProgram = { void, { u32 } },
	glGetUniformLocation = { i32, { u32, ptr } },
	glUniform1i = { void, { i32, i32 } },
	glGetUniformBlockIndex = { u32, { u32, ptr } },
	glUniformBlockBinding = { void, { u32, u32, u32 } },
	glGetActiveUniformBlockiv = { void, { u32, u32, u32, ptr } },

	glGenTextures = { void, { i32, ptr } },
	glDeleteTextures = { void, { i32, ptr } },
	glBindTexture = { void, { u32, u32 } },
	glActiveTexture = { void, { u32 } },
	glTexImage2D = { void, { u32, i32, i32, i32, i32, i32, u32, u32, ptr } },
	glTexSubImage2D = { void, { u32, i32, i32, i32, i32, i32, u32, u32, ptr } },
	glTexParameteri = { void, { u32, u32, i32 } },
	glGenSamplers = { void, { i32, ptr } },
	glDeleteSamplers = { void, { i32, ptr } },
	glSamplerParameteri = { void, { u32, u32, i32 } },
	glBindSampler = { void, { u32, u32 } },

	glGenFramebuffers = { void, { i32, ptr } },
	glDeleteFramebuffers = { void, { i32, ptr } },
	glBindFramebuffer = { void, { u32, u32 } },
	glFramebufferTexture2D = { void, { u32, u32, u32, u32, i32 } },
	glCheckFramebufferStatus = { u32, { u32 } },
	glBlitFramebuffer = { void, { i32, i32, i32, i32, i32, i32, i32, i32, u32, u32 } },
	glDrawBuffers = { void, { i32, ptr } },
	glReadBuffer = { void, { u32 } },
	glReadPixels = { void, { i32, i32, i32, i32, u32, u32, ptr } },

	glDrawArrays = { void, { u32, i32, i32 } },
}

-- Returns the GL function table (glfw.loadGL), e.g. gl.glClear(...). Raises an error naming a function the driver lacks.
const function load(glfw: any): { [string]: any }
	const defs: { [string]: any } = {}
	for name, d in DEFS do
		defs[name] = { returns = d[1], args = d[2] }
	end
	return glfw.loadGL(defs)
end

return {
	C = C,
	load = load,
}
