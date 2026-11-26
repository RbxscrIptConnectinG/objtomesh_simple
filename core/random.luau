--!strict

const random = {}
random.__index = random
random.__type = "Random"

export type randomData = {
	seed: number,
	read MULTIPLIER: number,
	read INCREMENT: number,
	read MODULUS: number,
}
export type random = typeof(setmetatable({} :: randomData, random))

function random.new(seed: number?): random
	const self = {
		seed = seed or if zune ~= nil then zune.time.timestampMillis() else os.clock(),

		MULTIPLIER = 0x19660D, --1664525
		INCREMENT = 0x3C6EF35F, --1013904223
		MODULUS = 2 ^ 32,
	}

	return setmetatable(self, random)
end

function random.generateRandomFloat(self: random): number
	self.seed = (self.seed * self.MULTIPLIER + self.INCREMENT) % self.MODULUS

	return self.seed / self.MODULUS
end

function random.NextNumber(self: random, min: number?, max: number?): number
	if min == nil and max == nil then
		return self:generateRandomFloat()
	end
	return min :: number + (self:generateRandomFloat() * (max :: number - min :: number))
end

function random.NextInteger(self: random, min: number, max: number): number
	return math.floor(min + (self:generateRandomFloat() * (max - min)))
end

function random.NextUnitVector(self: random, xyOnly: boolean?): vector
	return vector.create(
		self:NextNumber(-1, 1),
		self:NextNumber(-1, 1),
		if not xyOnly then self:NextNumber(-1, 1) else nil
	)
end

function random.Shuffle<U>(self: random, tbl: { U }): { U }
	for i = #tbl, 2, -1 do
		const j = self:NextInteger(1, i)
		tbl[i], tbl[j] = tbl[j], tbl[i]
	end
	return tbl
end

function random.Clone(self: random): random
	return setmetatable({
		seed = self.seed,
	}, { __index = self }) :: random
end

return random
