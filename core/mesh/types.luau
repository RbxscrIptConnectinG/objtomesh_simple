export type Tangent = { x: number, y: number, z: number, s: number }
export type Color = { r: number, g: number, b: number, a: number }

export type Bone = {
	name: string,
	parentIndex: number,
	lodParentIndex: number,
	culling: number,
	rotation: { number },
	position: { number },
}
export type Skin = {
	subsetIndices: { number },
	boneWeights: { number },
}
export type Subset = {
	facesBegin: number,
	facesLength: number,
	vertsBegin: number,
	vertsLength: number,
	boneIndices: { number },
}
export type Vertex = {
	position: {
		x: number,
		y: number,
		z: number,
	},
	normal: {
		x: number,
		y: number,
		z: number,
	},
	uv: {
		u: number,
		v: number,
		w: number,
	},

	tangent: Tangent?,
	color: Color?,
}

export type Face = {
	a: number,
	b: number,
	c: number,
}

export type MeshData = {
	vertices: { Vertex },
	faces: { Face },
	lodOffsets: { number }?,
	bones: { Bone }?,
	skinning: { Skin }?,
	subsets: { Subset }?,
	warnings: { string }?,
}

export type RawCorner = {
	p: number,
	t: number?,
	n: number?,
}

return {}
