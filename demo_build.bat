:: recomended.
@echo off
echo building objtomesh...
::src/new_branch/init.luau
zune bundle src/demo/init.luau src/demo/**/*.luau core/**/*.luau packages/**/*.luau libs/luau/** -f libs/bin/** -f assets/toMesh/** -f .luaurc -f fsAliases.json -f zune.toml --out=build/debug/demo.exe --debug --no_home --info=assets/toMesh/json/info.json --gitignore --compression=zstd --native -O2
:: <"where are we goin?"
:: >"home."
:: <"you don't have a home."
:: L peter griffin 💔

::ResourceHacker -open build/debug/objtomesh.exe -save build/debug/objtomesh.exe -resource assets/toMesh/images/icons/util/icon.ico -mask ICONGROUP,MAINICON, -action addoverwrite -log CONSOLE
::ResourceHacker.exe -open assets/toMesh/bin/version/version.rc -save assets/toMesh/bin/version/version.res -action compile -log CONSOLE
::ResourceHacker.exe -open build/debug/objtomesh.exe -save build/debug/objtomesh.exe -resource assets/toMesh/bin/version/version.res -action addoverwrite -mask VersionInfo,, -log CONSOLE
echo built objtomesh!