--[[
	renderer/gl/translate.luau - turns the Vulkan GLSL of the renderer (#version 450, sets / bindings, push constants) into GLSL an OpenGL context takes.

		const translate = require("./translate")
		const out = translate.run(source, "frag", 330)
		out.text        -- GLSL for glShaderSource ("#version 330 core" ...)
		out.samplers    -- { { name, set, binding } }  every sampler2D (the backend gives each one a texture unit)
		out.blocks      -- { { name, glName, kind = "push" | "ubo", base } } uniform blocks; a push block is a std140 block whose bytes are the push constant bytes from `base` on

	What changes:
		layout(set = S, binding = B) uniform sampler2D x;                 -> uniform sampler2D x;         (unit chosen by the backend from S:B)
		layout(set = S, binding = B, std140) uniform Name { ... } inst;   -> layout(std140) uniform Name { ... } inst;
		layout(push_constant) uniform Name { layout(offset = N) ... };    -> layout(std140) uniform Name_vs / Name_fs { ... }; (offset N becomes `base`)
		layout(location = N) in/out ... name;                             -> varyings are renamed by location (v_locN), vertex inputs and fragment outputs keep their location
		gl_VertexIndex / gl_InstanceIndex                                 -> gl_VertexID / gl_InstanceID
		vertex main                                                       -> vk_main + a wrapper that maps the depth range [0, 1] of Vulkan to the [-1, 1] of OpenGL
		#version 450                                                      -> #version <version> core
		#pragma lines are dropped; `#define NAME number` / #ifdef / #ifndef / #else / #endif are followed so that `set = SKIN_SET` resolves.
]]

export type Sampler = { name: string, set: number, binding: number }
export type Block = { name: string, glName: string, kind: "push" | "ubo", base: number }
export type Translated = { text: string, samplers: { Sampler }, blocks: { Block } }

const function words(s: string): { string }
	const out: { string } = {}
	for w in string.gmatch(s, "%S+") do
		table.insert(out, w)
	end
	return out
end

-- Replaces whole-word `from` by `to`.
const function renameWord(text: string, from: string, to: string): string
	return (string.gsub(text, "%f[%w_]" .. from .. "%f[^%w_]", to))
end

-- Values of `set = X` / `binding = X` inside a layout( ... ) list.
const function qualifier(list: string, key: string): number?
	const v = string.match(list, "%f[%w_]" .. key .. "%s*=%s*(%d+)")
	return if v then tonumber(v) else nil
end

const function stripComments(src: string): string
	local s = string.gsub(src, "/%*.-%*/", function(m: string)
		return string.rep("\n", select(2, string.gsub(m, "\n", "")))
	end)
	s = string.gsub(s, "//[^\n]*", "")
	return s
end

-- `version` is the GLSL version number of the context (330 for OpenGL 3.3, 410 for 4.1, 450 for 4.5, ...).
const function run(source: string, stage: "vert" | "frag", version: number): Translated
	const src = stripComments(source)
	const samplers: { Sampler } = {}
	const blocks: { Block } = {}
	const renames: { { string } } = {}
	const out: { string } = {}
	const defines: { [string]: string } = {}
	-- conditional stack: each entry is { active, parentActive }
	const stack: { { boolean } } = {}
	local active = true
	local block: Block? = nil -- the push block being copied (its `layout(offset = N)` lines are dropped)
	local blockBaseSet = false

	for line in string.gmatch(src .. "\n", "([^\n]*)\n") do
		local l = line
		-- preprocessor bookkeeping
		const directive = string.match(l, "^%s*#%s*(%a+)")
		if directive == "version" then
			l = `#version {version} core`
		elseif directive == "pragma" then
			l = ""
		elseif directive == "ifdef" or directive == "ifndef" then
			const name = string.match(l, "^%s*#%s*%a+%s+([%w_]+)")
			const has = defines[name or ""] ~= nil
			table.insert(stack, { active, if directive == "ifdef" then has else not has })
			active = active and (if directive == "ifdef" then has else not has)
		elseif directive == "if" or directive == "elif" then
			-- not evaluated: the GLSL compiler decides; nothing under it may declare layouts we need to follow
			if directive == "if" then
				table.insert(stack, { active, true })
			end
		elseif directive == "else" then
			const top = stack[#stack]
			if top then
				-- the branch taken before was top[2]; the else branch is the other one
				active = top[1] and not top[2]
				top[2] = not top[2]
			end
		elseif directive == "endif" then
			const top = stack[#stack]
			if top then
				active = top[1]
				table.remove(stack)
			end
		elseif directive == "define" and active then
			const name, value = string.match(l, "^%s*#%s*define%s+([%w_]+)%s+(%S+)%s*$")
			if name then
				defines[name] = value
			end
		elseif directive == "undef" and active then
			const name = string.match(l, "^%s*#%s*undef%s+([%w_]+)")
			if name then
				defines[name] = nil
			end
		elseif directive == nil and active then
			-- declarations
			if string.find(l, "layout", 1, true) or block ~= nil then
				-- defined names inside layout( ... ) lists (set = SKIN_SET)
				l = string.gsub(l, "layout%s*%(([^)]*)%)", function(list: string)
					local fixed = list
					for name, value in defines do
						fixed = renameWord(fixed, name, value)
					end
					return "layout(" .. fixed .. ")"
				end)
				if block ~= nil then
					-- inside a push block: members. The first offset is the block's base.
					l = string.gsub(l, "layout%s*%(%s*offset%s*=%s*(%d+)%s*%)%s*", function(n: string)
						if not blockBaseSet then
							(block :: Block).base = tonumber(n) :: number
							blockBaseSet = true
						end
						return ""
					end)
					if string.find(l, "}", 1, true) then
						block = nil
					end
				else
					const pushName, pushRest = string.match(l, "layout%s*%(%s*push_constant%s*%)%s*uniform%s+([%w_]+)%s*{(.*)$")
					if pushName then
						const glName = `{pushName}_{stage}`
						const b: Block = { name = pushName, glName = glName, kind = "push", base = 0 }
						table.insert(blocks, b)
						block, blockBaseSet = b, false
						local rest = string.gsub(pushRest, "layout%s*%(%s*offset%s*=%s*(%d+)%s*%)%s*", function(n: string)
							if not blockBaseSet then
								b.base = tonumber(n) :: number
								blockBaseSet = true
							end
							return ""
						end)
						if string.find(rest, "}", 1, true) then
							block = nil
						end
						l = "layout(std140) uniform " .. glName .. " {" .. rest
					else
						const list, uboName = string.match(l, "layout%s*%(([^)]*)%)%s*uniform%s+([%w_]+)%s*{")
						if list and qualifier(list, "binding") then
							table.insert(blocks, { name = uboName, glName = uboName, kind = "ubo", base = 0 })
							l = string.gsub(l, "layout%s*%([^)]*%)%s*uniform", "layout(std140) uniform", 1)
						else
							const sList, sType, sName = string.match(l, "layout%s*%(([^)]*)%)%s*uniform%s+(sampler%w+)%s+([%w_]+)%s*;")
							if sList then
								table.insert(samplers, {
									name = sName,
									set = qualifier(sList, "set") or 0,
									binding = qualifier(sList, "binding") or 0,
								})
								l = string.gsub(l, "layout%s*%([^)]*%)%s*uniform", "uniform", 1)
							else
								const loc, rest = string.match(l, "layout%s*%(%s*location%s*=%s*(%d+)%s*%)%s*(.-)%s*;")
								if loc then
									const w = words(rest)
									local dir: string? = nil
									for _, x in w do
										if x == "in" or x == "out" then
											dir = x
										end
									end
									const name = w[#w]
									const inOut = (stage == "vert" and dir == "in") or (stage == "frag" and dir == "out")
									if dir ~= nil and not inOut then
										-- interstage variable: named by its location in both stages
										const newName = `v_loc{loc}`
										local decl = string.gsub(rest, "%f[%w_]" .. name .. "$", newName)
										table.insert(renames, { name, newName })
										l = decl .. ";"
									end
								end
							end
						end
					end
				end
			end
		end
		table.insert(out, l)
	end

	local text = table.concat(out, "\n")
	for _, r in renames do
		text = renameWord(text, r[1], r[2])
	end
	text = renameWord(text, "gl_VertexIndex", "gl_VertexID")
	text = renameWord(text, "gl_InstanceIndex", "gl_InstanceID")
	if stage == "vert" then
		local replaced = false
		text = string.gsub(text, "void%s+main%s*%(%s*%)", function()
			replaced = true
			return "void vk_main()"
		end, 1)
		if not replaced then
			error("shader: the vertex shader has no void main()", 0)
		end
		text ..= "\nvoid main() {\n\tvk_main();\n\tgl_Position.z = gl_Position.z * 2.0 - gl_Position.w;\n}\n"
	end
	return { text = text, samplers = samplers, blocks = blocks }
end

return {
	run = run,
}
