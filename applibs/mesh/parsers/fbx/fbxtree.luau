--!strict
-- importers/fbxtree.luau - The generic node tree both FBX readers (binary and
-- ASCII) produce, plus a few lookup helpers. An FBX file is a list of named
-- nodes, each with a list of property values and nested child nodes.
--
--   Objects: { Model: 1234, "Model::Cube", "Mesh" { Properties70: { P: ... } } }
--
-- Property values are numbers, strings, booleans, or flat number arrays (for
-- the big vertex / index arrays).

export type Prop = number | string | boolean | { number }

export type Node = {
	name: string,
	props: { Prop },
	children: { Node },
}

local Tree = {}

function Tree.new(name: string): Node
	return { name = name, props = {}, children = {} }
end

-- First child with this name.
function Tree.child(node: Node, name: string): Node?
	for _, child in node.children do
		if child.name == name then
			return child
		end
	end
	return nil
end

-- All children with this name, in file order.
function Tree.all(node: Node, name: string): { Node }
	local out: { Node } = {}
	for _, child in node.children do
		if child.name == name then
			table.insert(out, child)
		end
	end
	return out
end

-- Property `index` (1-based) as a number, or the fallback.
function Tree.number(node: Node, index: number, fallback: number): number
	local v = node.props[index]
	if type(v) == "number" then
		return v
	end
	return fallback
end

function Tree.string(node: Node, index: number, fallback: string): string
	local v = node.props[index]
	if type(v) == "string" then
		return v
	end
	return fallback
end

-- Property `index` as a flat number array, or nil.
function Tree.array(node: Node, index: number): { number }?
	local v = node.props[index]
	if type(v) == "table" then
		return v :: { number }
	end
	return nil
end

-- The number array held by the named child (Vertices, PolygonVertexIndex, ...).
function Tree.childArray(node: Node, name: string): { number }?
	local child = Tree.child(node, name)
	if child then
		return Tree.array(child, 1)
	end
	return nil
end

return Tree
