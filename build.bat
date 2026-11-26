:: recomended.
@echo off
echo building objtomesh...
::src/new_branch/init.luau
zune bundle src/zune_test.luau src/new_branch/**/*.luau core/**/*.luau packages/**/*.luau libs/luau/** -f libs/bin/** -f assets/toMesh/** -f .luaurc -f zune.toml --out=build/debug/objtomesh.exe --debug --no_home --info=assets/toMesh/json/info.json
:: <"where are we goin?"
:: >"home."
:: <"you don't have a home."
:: L peter griffin 💔

::ResourceHacker -open build/debug/objtomesh.exe -save build/debug/objtomesh.exe -resource assets/toMesh/images/icons/util/icon.ico -mask ICONGROUP,MAINICON, -action addoverwrite -log CONSOLE
::ResourceHacker.exe -open assets/toMesh/bin/version/version.rc -save assets/toMesh/bin/version/version.res -action compile -log CONSOLE
::ResourceHacker.exe -open build/debug/objtomesh.exe -save build/debug/objtomesh.exe -resource assets/toMesh/bin/version/version.res -action addoverwrite -mask VersionInfo,, -log CONSOLE
echo built objtomesh!