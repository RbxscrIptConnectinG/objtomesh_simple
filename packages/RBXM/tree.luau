--!strict
-- rbxm/tree.luau - Small helpers for building and walking instance trees.

local Types = require("./types")
local Value = require("./value")

type Instance = Types.Instance

local Tree = {}

-- New detached instance. `name` becomes its Name property.
function Tree.new(className: string, name: string?): Instance
	local inst: Instance = {
		className = className,
		isService = false,
		properties = {},
		children = {},
		parent = nil,
	}
	inst.properties.Name = Value.String(name or className)
	return inst
end

function Tree.getName(inst: Instance): string
	local name = inst.properties.Name
	if name and name.type == "String" then
		return name.value
	end
	return inst.className
end

-- Reparents (removing from the old parent's children). Pass nil to detach.
function Tree.setParent(child: Instance, parent: Instance?)
	local old = child.parent
	if old then
		local i = table.find(old.children, child)
		if i then
			table.remove(old.children, i)
		end
	end
	child.parent = parent
	if parent then
		table.insert(parent.children, child)
	end
end

-- Parents `child` to `parent` and returns the child (handy for chaining).
function Tree.add(parent: Instance, child: Instance): Instance
	Tree.setParent(child, parent)
	return child
end

function Tree.findFirstChild(inst: Instance, name: string, recursive: boolean?): Instance?
	for _, child in inst.children do
		if Tree.getName(child) == name then
			return child
		end
	end
	if recursive then
		for _, child in inst.children do
			local found = Tree.findFirstChild(child, name, true)
			if found then
				return found
			end
		end
	end
	return nil
end

-- Depth-first pre-order walk over every instance under `roots`.
function Tree.walk(roots: { Instance }, visit: (inst: Instance, depth: number) -> ())
	local function go(inst: Instance, depth: number)
		visit(inst, depth)
		for _, child in inst.children do
			go(child, depth + 1)
		end
	end
	for _, root in roots do
		go(root, 0)
	end
end

return Tree
