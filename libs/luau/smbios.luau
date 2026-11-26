--!strict
--[[
	smbios.luau - reads and parses the SMBIOS / DMI tables of the machine: motherboard (baseboard) serial number, system, BIOS, chassis.

	const smbios = require("@libs/luau/smbios")

	const serial, err = smbios.motherboardSerial()       -- "PF3XXXXX" | nil (placeholder / not available; err says why)
	const board, err = smbios.baseboard()
	if board then
		print(board.manufacturer, board.product, board.version, board.serialNumber, board.rawSerialNumber, board.assetTag)
	end
	const system = smbios.system()                       -- manufacturer, product, version, serialNumber, uuid, sku, family
	const bios = smbios.bios()                           -- vendor, version, releaseDate, ...
	const chassis = smbios.chassis()

	Lower level:
	const data, err = smbios.read()                      -- the raw structure table (buffer)
	const structures = smbios.parse(data)                -- { { type = 2, handle = 2, length = 15, data = buffer, strings = { ... } }, ... }
	smbios.stringAt(structure, 0x07)                     -- the string whose index is stored at that offset of the structure (nil if none)

	serialNumber is nil when the firmware only holds a placeholder ("To be filled by O.E.M.", "Default string", "None", all zeros, ...);
	rawSerialNumber is always what the table says. smbios.isPlaceholder(text) is the test used.

	Where the data comes from (no external programs, no WMI, no admin rights on Windows):
		Windows  GetSystemFirmwareTable('RSMB') from kernel32 through zune.ffi - the raw SMBIOS table
		Linux    /sys/firmware/dmi/tables/DMI (the raw table, root only); without it /sys/class/dmi/id/board_* (the serial number is root only
		         there as well, so it comes back nil with an error that says so)
		macOS / others: not supported (smbios.read returns nil and an error)

	About "parsing" the serial itself: its format is up to the board maker (an ASUS, MSI or Gigabyte serial is just a string), there is no
	standard that encodes a date or model in it, so this module returns the text as is.

	Untested on real hardware (written from the DMTF SMBIOS reference specification 3.x and the Win32 documentation); typechecked with luau-lsp.
]]

const ffi = zune.ffi
const T = ffi.types

const module = {}

export type Structure = {
	type: number,
	length: number, -- length of the formatted area (header included)
	handle: number,
	data: buffer, -- the formatted area, header included (offsets in the SMBIOS specification are offsets into this buffer)
	strings: { string }, -- the string set that follows the formatted area (index 1 = string number 1)
}

export type Baseboard = {
	manufacturer: string?,
	product: string?,
	version: string?,
	serialNumber: string?, -- nil for placeholders
	rawSerialNumber: string?,
	assetTag: string?,
	locationInChassis: string?,
	boardType: string?, -- "Motherboard", "Server Blade", ...
	chassisHandle: number?,
}

export type System = {
	manufacturer: string?,
	product: string?,
	version: string?,
	serialNumber: string?,
	rawSerialNumber: string?,
	uuid: string?, -- nil when the firmware has none / all zeros / all 0xFF
	sku: string?,
	family: string?,
}

export type Bios = {
	vendor: string?,
	version: string?,
	releaseDate: string?,
	biosMajor: number?,
	biosMinor: number?,
	firmwareMajor: number?,
	firmwareMinor: number?,
}

export type Chassis = {
	manufacturer: string?,
	chassisType: string?,
	version: string?,
	serialNumber: string?,
	rawSerialNumber: string?,
	assetTag: string?,
}

--------------------------------------------------------------------------
-- Reading the raw table
--------------------------------------------------------------------------

const PROVIDER_RSMB = 0x52534D42 -- 'RSMB'

const function readWindows(): (buffer?, string?)
	const signatures: { [string]: { returns: any, args: { any } } } = {
		GetSystemFirmwareTable = { returns = T.u32, args = { T.u32, T.u32, T.pointer, T.u32 } },
	}
	const ok, lib = pcall(ffi.dlopen, "kernel32.dll", signatures)
	if not ok then
		return nil, `smbios: could not load kernel32.dll: {lib}`
	end
	const size = lib.GetSystemFirmwareTable(PROVIDER_RSMB, 0, ffi.null, 0) :: number
	if size == 0 then
		return nil, "smbios: GetSystemFirmwareTable('RSMB') returned 0 (no SMBIOS table available)"
	end
	const native = ffi.alloc(size, 8)
	const got = lib.GetSystemFirmwareTable(PROVIDER_RSMB, 0, native, size) :: number
	if got == 0 or got > size then
		ffi.free(native)
		return nil, "smbios: GetSystemFirmwareTable('RSMB') failed"
	end
	const raw = buffer.create(got)
	native:read(0, raw, 0, got)
	ffi.free(native)
	-- RawSMBIOSData: u8 Used20CallingMethod, u8 Major, u8 Minor, u8 DmiRevision, u32 Length, then the structure table
	if got < 8 then
		return nil, "smbios: the firmware table is too short"
	end
	const length = math.min(buffer.readu32(raw, 4), got - 8)
	const table_ = buffer.create(length)
	buffer.copy(table_, 0, raw, 8, length)
	return table_, nil
end

const function readLinux(): (buffer?, string?)
	const ok, content = pcall(function(): buffer
		return zune.fs.readFileSync("/sys/firmware/dmi/tables/DMI", true)
	end)
	if ok and typeof(content) == "buffer" then
		return content :: buffer, nil
	end
	return nil, `smbios: cannot read /sys/firmware/dmi/tables/DMI ({content}); it needs root`
end

-- The raw SMBIOS structure table. Returns nil and a reason when it is not available.
function module.read(): (buffer?, string?)
	const platform = zune.platform.os
	if platform == "windows" then
		return readWindows()
	elseif platform == "linux" then
		return readLinux()
	end
	return nil, `smbios: not supported on {platform}`
end

--------------------------------------------------------------------------
-- Parsing
--------------------------------------------------------------------------

-- Splits the table into structures. Stops at the end-of-table structure (type 127) or at damaged data.
function module.parse(data: buffer): { Structure }
	const out: { Structure } = {}
	const size = buffer.len(data)
	local pos = 0
	while pos + 4 <= size do
		const kind = buffer.readu8(data, pos)
		const length = buffer.readu8(data, pos + 1)
		if length < 4 or pos + length > size then
			break
		end
		const handle = buffer.readu16(data, pos + 2)

		-- the string set: NUL-terminated strings followed by one more NUL (an empty set is just two NULs)
		const strings: { string } = {}
		local cursor = pos + length
		if cursor < size and buffer.readu8(data, cursor) == 0 then
			cursor += 2
		else
			while cursor < size and buffer.readu8(data, cursor) ~= 0 do
				local stop = cursor
				while stop < size and buffer.readu8(data, stop) ~= 0 do
					stop += 1
				end
				table.insert(strings, buffer.readstring(data, cursor, stop - cursor))
				cursor = stop + 1
			end
			cursor += 1 -- the NUL that ends the set
		end

		const formatted = buffer.create(length)
		buffer.copy(formatted, 0, data, pos, length)
		table.insert(out, { type = kind, length = length, handle = handle, data = formatted, strings = strings })
		if kind == 127 then
			break
		end
		pos = cursor
	end
	return out
end

const function trim(s: string): string
	const front = string.gsub(s, "^%s+", "")
	const both = string.gsub(front, "%s+$", "")
	return both
end

-- The string whose number is stored at `offset` of the structure (strings are numbered from 1, 0 = none).
function module.stringAt(structure: Structure, offset: number): string?
	if offset >= structure.length then
		return nil -- the field does not exist in this (older) version of the structure
	end
	const index = buffer.readu8(structure.data, offset)
	if index == 0 then
		return nil
	end
	local text = structure.strings[index]
	if text == nil then
		return nil
	end
	text = trim(text)
	if text == "" then
		return nil
	end
	return text
end

const function u8At(structure: Structure, offset: number): number?
	if offset >= structure.length then
		return nil
	end
	return buffer.readu8(structure.data, offset)
end

const function u16At(structure: Structure, offset: number): number?
	if offset + 2 > structure.length then
		return nil
	end
	return buffer.readu16(structure.data, offset)
end

--------------------------------------------------------------------------
-- Placeholder detection
--------------------------------------------------------------------------

const PLACEHOLDERS: { [string]: boolean } = {
	["to be filled by o.e.m."] = true,
	["to be filled by oem"] = true,
	["to be filled by o.e.m"] = true,
	["default string"] = true,
	["default"] = true,
	["none"] = true,
	["n/a"] = true,
	["na"] = true,
	["not specified"] = true,
	["not applicable"] = true,
	["not available"] = true,
	["unknown"] = true,
	["o.e.m."] = true,
	["oem"] = true,
	["system serial number"] = true,
	["base board serial number"] = true,
	["chassis serial number"] = true,
	["serial number"] = true,
	["type2 - board serial number"] = true,
	["123456789"] = true,
	["1234567890"] = true,
	["0123456789"] = true,
}

-- True for text that firmware makers leave in a field they did not fill in.
function module.isPlaceholder(value: string?): boolean
	if value == nil then
		return true
	end
	const text = string.lower(trim(value))
	if text == "" or PLACEHOLDERS[text] then
		return true
	end
	-- 0000000, FFFFFFFF, xxxxxxxx, ........
	if #text >= 2 and text == string.rep(string.sub(text, 1, 1), #text) and string.find(text, "^[0fx%.%-_]") then
		return true
	end
	return false
end

const function usable(value: string?): string?
	if module.isPlaceholder(value) then
		return nil
	end
	return value
end

--------------------------------------------------------------------------
-- Typed readers
--------------------------------------------------------------------------

const BOARD_TYPES: { [number]: string } = {
	[1] = "Unknown",
	[2] = "Other",
	[3] = "Server Blade",
	[4] = "Connectivity Switch",
	[5] = "System Management Module",
	[6] = "Processor Module",
	[7] = "I/O Module",
	[8] = "Memory Module",
	[9] = "Daughter Board",
	[10] = "Motherboard",
	[11] = "Processor/Memory Module",
	[12] = "Processor/IO Module",
	[13] = "Interconnect Board",
}

const CHASSIS_TYPES: { [number]: string } = {
	[1] = "Other",
	[2] = "Unknown",
	[3] = "Desktop",
	[4] = "Low Profile Desktop",
	[5] = "Pizza Box",
	[6] = "Mini Tower",
	[7] = "Tower",
	[8] = "Portable",
	[9] = "Laptop",
	[10] = "Notebook",
	[11] = "Hand Held",
	[12] = "Docking Station",
	[13] = "All in One",
	[14] = "Sub Notebook",
	[15] = "Space-saving",
	[16] = "Lunch Box",
	[17] = "Main Server Chassis",
	[18] = "Expansion Chassis",
	[19] = "SubChassis",
	[20] = "Bus Expansion Chassis",
	[21] = "Peripheral Chassis",
	[22] = "RAID Chassis",
	[23] = "Rack Mount Chassis",
	[24] = "Sealed-case PC",
	[25] = "Multi-system chassis",
	[26] = "Compact PCI",
	[27] = "Advanced TCA",
	[28] = "Blade",
	[29] = "Blade Enclosure",
	[30] = "Tablet",
	[31] = "Convertible",
	[32] = "Detachable",
	[33] = "IoT Gateway",
	[34] = "Embedded PC",
	[35] = "Mini PC",
	[36] = "Stick PC",
}

const function find(structures: { Structure }, kind: number): Structure?
	for _, s in structures do
		if s.type == kind then
			return s
		end
	end
	return nil
end

-- 16 bytes -> "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx". SMBIOS 2.6+ stores the first three fields little-endian.
const function formatUuid(s: Structure, offset: number): string?
	if offset + 16 > s.length then
		return nil
	end
	const b = s.data
	local allZero, allOnes = true, true
	for i = 0, 15 do
		const v = buffer.readu8(b, offset + i)
		allZero = allZero and v == 0
		allOnes = allOnes and v == 0xFF
	end
	if allZero or allOnes then
		return nil
	end
	const function hex(i: number): string
		return string.format("%02x", buffer.readu8(b, offset + i))
	end
	return `{hex(3)}{hex(2)}{hex(1)}{hex(0)}-{hex(5)}{hex(4)}-{hex(7)}{hex(6)}-{hex(8)}{hex(9)}-{hex(10)}{hex(11)}{hex(12)}{hex(13)}{hex(14)}{hex(15)}`
end

-- Parses the table once and keeps it: the hardware does not change while the script runs.
local cache: { Structure }? = nil

const function structures(): ({ Structure }?, string?)
	if cache ~= nil then
		return cache, nil
	end
	const data, err = module.read()
	if data == nil then
		return nil, err
	end
	cache = module.parse(data)
	return cache, nil
end

-- Forgets the cached table (the next call reads it again).
function module.refresh()
	cache = nil
end

function module.readBaseboard(list: { Structure }): Baseboard?
	const s = find(list, 2)
	if s == nil then
		return nil
	end
	const raw = module.stringAt(s, 0x07)
	const boardType = u8At(s, 0x0D)
	return {
		manufacturer = module.stringAt(s, 0x04),
		product = module.stringAt(s, 0x05),
		version = module.stringAt(s, 0x06),
		serialNumber = usable(raw),
		rawSerialNumber = raw,
		assetTag = usable(module.stringAt(s, 0x08)),
		locationInChassis = module.stringAt(s, 0x0A),
		boardType = if boardType then BOARD_TYPES[boardType] else nil,
		chassisHandle = u16At(s, 0x0B),
	}
end

function module.readSystem(list: { Structure }): System?
	const s = find(list, 1)
	if s == nil then
		return nil
	end
	const raw = module.stringAt(s, 0x07)
	return {
		manufacturer = module.stringAt(s, 0x04),
		product = module.stringAt(s, 0x05),
		version = module.stringAt(s, 0x06),
		serialNumber = usable(raw),
		rawSerialNumber = raw,
		uuid = formatUuid(s, 0x08),
		sku = usable(module.stringAt(s, 0x19)),
		family = module.stringAt(s, 0x1A),
	}
end

function module.readBios(list: { Structure }): Bios?
	const s = find(list, 0)
	if s == nil then
		return nil
	end
	local firmwareMajor, firmwareMinor = u8At(s, 0x16), u8At(s, 0x17)
	if firmwareMajor == 0xFF then
		firmwareMajor, firmwareMinor = nil, nil
	end
	local biosMajor, biosMinor = u8At(s, 0x14), u8At(s, 0x15)
	if biosMajor == 0xFF then
		biosMajor, biosMinor = nil, nil
	end
	return {
		vendor = module.stringAt(s, 0x04),
		version = module.stringAt(s, 0x05),
		releaseDate = module.stringAt(s, 0x08),
		biosMajor = biosMajor,
		biosMinor = biosMinor,
		firmwareMajor = firmwareMajor,
		firmwareMinor = firmwareMinor,
	}
end

function module.readChassis(list: { Structure }): Chassis?
	const s = find(list, 3)
	if s == nil then
		return nil
	end
	const raw = module.stringAt(s, 0x07)
	const kind = u8At(s, 0x05)
	return {
		manufacturer = module.stringAt(s, 0x04),
		chassisType = if kind then CHASSIS_TYPES[bit32.band(kind, 0x7F)] else nil,
		version = module.stringAt(s, 0x06),
		serialNumber = usable(raw),
		rawSerialNumber = raw,
		assetTag = usable(module.stringAt(s, 0x08)),
	}
end

--------------------------------------------------------------------------
-- Linux without root: /sys/class/dmi/id
--------------------------------------------------------------------------

const function sysfs(name: string): string?
	const ok, content = pcall(function(): string
		return zune.fs.readFileSync(`/sys/class/dmi/id/{name}`, false)
	end)
	if not ok or type(content) ~= "string" then
		return nil
	end
	const text = trim(content)
	if text == "" then
		return nil
	end
	return text
end

const function baseboardFromSysfs(): Baseboard?
	const manufacturer, product = sysfs("board_vendor"), sysfs("board_name")
	if manufacturer == nil and product == nil then
		return nil
	end
	const raw = sysfs("board_serial")
	return {
		manufacturer = manufacturer,
		product = product,
		version = sysfs("board_version"),
		serialNumber = usable(raw),
		rawSerialNumber = raw,
		assetTag = usable(sysfs("board_asset_tag")),
		locationInChassis = nil,
		boardType = nil,
		chassisHandle = nil,
	}
end

--------------------------------------------------------------------------
-- Public functions
--------------------------------------------------------------------------

-- The motherboard (SMBIOS type 2). Returns nil and a reason when it cannot be read.
function module.baseboard(): (Baseboard?, string?)
	const list, err = structures()
	if list == nil then
		if zune.platform.os == "linux" then
			const board = baseboardFromSysfs()
			if board then
				return board, if board.rawSerialNumber == nil then "the serial number needs root (/sys/class/dmi/id/board_serial)" else nil
			end
		end
		return nil, err
	end
	const board = module.readBaseboard(list)
	if board == nil then
		return nil, "smbios: the table has no baseboard (type 2) structure"
	end
	return board, nil
end

-- Just the serial number: nil for placeholders, with the reason as the second value.
function module.motherboardSerial(): (string?, string?)
	const board, err = module.baseboard()
	if board == nil then
		return nil, err
	end
	if board.serialNumber == nil then
		return nil, err or (if board.rawSerialNumber then `the firmware only has a placeholder ("{board.rawSerialNumber}")` else "the firmware has no serial number")
	end
	return board.serialNumber, nil
end

function module.system(): (System?, string?)
	const list, err = structures()
	if list == nil then
		return nil, err
	end
	const system = module.readSystem(list)
	if system == nil then
		return nil, "smbios: the table has no system (type 1) structure"
	end
	return system, nil
end

function module.bios(): (Bios?, string?)
	const list, err = structures()
	if list == nil then
		return nil, err
	end
	const bios = module.readBios(list)
	if bios == nil then
		return nil, "smbios: the table has no BIOS (type 0) structure"
	end
	return bios, nil
end

function module.chassis(): (Chassis?, string?)
	const list, err = structures()
	if list == nil then
		return nil, err
	end
	const chassis = module.readChassis(list)
	if chassis == nil then
		return nil, "smbios: the table has no chassis (type 3) structure"
	end
	return chassis, nil
end

return module
