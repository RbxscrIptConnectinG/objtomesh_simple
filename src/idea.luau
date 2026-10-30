local fs = zune.fs
local serde = zune.serde
local net = zune.net
local Rbxm = require("@pkgs/rbxm")
local Sift = require("@pkgs/Sift")

local mesh = require("@applibs/mesh")
local mesh_advanced = mesh.advanced

--[[local ok = mesh_advanced.decompile(zune.fs.readFileSync("src/other/monkey_model_ok_bones.mesh"))
local not_ok = mesh_advanced.decompile(zune.fs.readFileSync("src/other/monkey_not_ok.mesh"))

fs.writeFileSync("src/ok.json", serde.json5.encode(ok:read():meshData()))
fs.writeFileSync("src/not_ok.json", serde.json5.encode(not_ok:read():meshData()))]]

local out = mesh.parsers.fbx.parse(fs.readFileSync("src/other/monkeh.fbx"))

local output, rbxm_output = require("@applibs/mesh/encoders/v7.00")(out)

print(buffer.tostring(mesh_advanced.decompile(output):read():chunk("IMPRINT").data))
print(buffer.tostring(mesh_advanced.decompile(output):read():chunk("UNITIME").data))

fs.writeFileSync("src/other/cool_model.mesh", output)
fs.writeFileSync("src/other/cool_model_bones.rbxm", rbxm_output)
