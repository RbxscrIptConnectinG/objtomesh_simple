--!strict

local random = {}
random.__index = random
random.__type = "Random"

export type random<T...> = typeof(random) & {

	-- props

	seed: number,
	MULTIPLIER: number,
	INCREMENT: number,
	MODULUS: number,

	-- functions

	generateRandomFloat: (self: random<T...>) -> number,
	NextNumber: (self: random<T...>, min: number, max: number) -> number,
	NextInteger: (self: random<T...>, min: number, max: number) -> number,
	NextUnitVector: (self: random<T...>, xyOnly: boolean?) -> vector,
	Shuffle: <U>(self: random<T...>, tbl: { U }) -> { U },
	Clone: <T>(self: random<T...>) -> random<T...>,
}

function random.new<T...>(seed: number?): random<T...>
	local self = setmetatable(
		{
			seed = seed or if zune ~= nil then zune.time.timestampMillis() else os.clock(),

			MULTIPLIER = 0x19660D, --1664525
			INCREMENT = 0x3C6EF35F, --1013904223
			MODULUS = 2 ^ 32,
		} :: random<T...>,
		random
	)

	return self
end

function random.generateRandomFloat<T...>(self: random<T...>): number
	self.seed = (self.seed * self.MULTIPLIER + self.INCREMENT) % self.MODULUS

	return self.seed / self.MODULUS
end

function random.NextNumber<T...>(self: random<T...>, min: number, max: number): number
	if min == nil and max == nil then
		return self:generateRandomFloat()
	end
	return min + (self:generateRandomFloat() * (max - min))
end

function random.NextInteger<T...>(self: random<T...>, min: number, max: number): number
	return math.floor(min + (self:generateRandomFloat() * (max - min)))
end

function random.NextUnitVector<T...>(self: random<T...>, xyOnly: boolean?): vector
	return vector.create(
		self:NextNumber(-1, 1),
		self:NextNumber(-1, 1),
		if not xyOnly then self:NextNumber(-1, 1) else nil
	)
end

function random.Shuffle<U, T...>(self: random<T...>, tbl: { U }): { U }
	for i = #tbl, 2, -1 do
		local j = self:NextInteger(1, i)
		tbl[i], tbl[j] = tbl[j], tbl[i]
	end
	return tbl
end

function random.Clone<T...>(self: random<T...>): random<T...>
	return setmetatable(
		{
			seed = self.seed,
		} :: random<T...>,
		{ __index = self }
	)
end

return random
