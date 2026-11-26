# Building `vkui_imgui` (the Dear ImGui wrapper)

vkui's debug overlay uses [Dear ImGui](https://github.com/ocornut/imgui) through one small C++ file, `libs/luau/framework/ui/imgui/wrapper/vkui_imgui.cpp`. You compile that file **once** into a shared library
(`vkui_imgui.dll` / `libvkui_imgui.so` / `libvkui_imgui.dylib`) and put it where Zune can find it. It takes a minute and needs nothing but a C++ compiler and the ImGui sources.

> Status: the wrapper was compiled on Linux with g++ against ImGui **1.93.0** and **1.91.9** (and with clang++ against 1.93.0) and smoke-tested with a fake renderer (font texture create / grow / destroy, draw geometry, input, AddressSanitizer clean).
> The Windows and macOS commands below are the standard ones for those compilers but have **not** been run by me. Treat them as a starting point.

## What you need

* A C++17 compiler for the **same CPU architecture as Zune** (64-bit x86 on a normal Windows PC; Apple-silicon Macs: arm64).
  * Windows: [w64devkit](https://github.com/skeeto/w64devkit/releases) / MinGW-w64 (g++), **or** Visual Studio's C++ build tools (MSVC).
  * Linux: `g++` (or clang++). macOS: `clang++` from the Xcode command line tools.
* Dear ImGui sources. Newest tag at the time of writing is `v1.93.0`; anything from **1.91.2** up works (1.92+ is what the code is written for: dynamic fonts, texture requests).

```text
git clone --depth 1 --branch v1.93.0 https://github.com/ocornut/imgui.git
```

(or download the zip of a release from <https://github.com/ocornut/imgui/releases> and unpack it). Below, `<IMGUI>` is the folder that contains `imgui.cpp` and `imgui.h`.
You do **not** need to compile ImGui's own files: `vkui_imgui.cpp` includes them itself (a "unity build"), so one compiler command is all.

## Windows

Run these in the folder that contains `libs\luau\framework\ui\imgui\wrapper\vkui_imgui.cpp` (the project root).

**MinGW-w64 / w64devkit (g++)**

```text
g++ -std=c++17 -O2 -shared -static-libgcc -static-libstdc++ -I<IMGUI> -o vkui_imgui.dll libs\luau\framework\ui\imgui\wrapper\vkui_imgui.cpp
```

`-static-libgcc -static-libstdc++` keep the DLL from depending on `libstdc++-6.dll` / `libgcc_s_seh-1.dll`. If the DLL still refuses to load, add `-static` (also embeds winpthread).
Check what it depends on with `objdump -p vkui_imgui.dll | findstr "DLL Name"`: only Windows system DLLs (`KERNEL32`, `USER32`, `msvcrt`/`api-ms-win-crt-*`) should be listed.

**MSVC** (open the *x64 Native Tools Command Prompt for VS*)

```text
cl /nologo /std:c++17 /O2 /EHsc /utf-8 /MT /LD /I<IMGUI> libs\luau\framework\ui\imgui\wrapper\vkui_imgui.cpp /Fe:vkui_imgui.dll
```

`/MT` links the C runtime statically (no "VCRUNTIME140.dll missing" on other PCs), `/LD` makes a DLL. The `.lib` / `.exp` files it also writes can be deleted.

## Linux

```text
g++ -std=c++17 -O2 -shared -fPIC -fvisibility=hidden -I<IMGUI> -o libvkui_imgui.so libs/luau/framework/ui/imgui/wrapper/vkui_imgui.cpp
```

## macOS

```text
clang++ -std=c++17 -O2 -dynamiclib -fvisibility=hidden -I<IMGUI> -o libvkui_imgui.dylib libs/luau/framework/ui/imgui/wrapper/vkui_imgui.cpp
```

Add `-arch arm64` or `-arch x86_64` to match your Zune binary (check with `file $(which zune)`).

## Use it

1. Put the library next to the script you run (the working directory), or anywhere and tell vkui where:

```luau
ui.createApp({ debug = { library = "C:/tools/vkui_imgui.dll" } })     -- explicit path
-- or set the environment variable VKUI_IMGUI_LIBRARY, or just  debug = true  when the file is in the working directory
```

2. Quick check without opening a window:

```luau
local native = require("@libs/luau/framework/ui/imgui/native")
print(native.open())                                           -- the path that was loaded
print(native.readCString(native.fn("version")()), native.fn("versionNum")(), native.fn("apiVersion")())
```

It should print something like `vkui_imgui.dll`, `1.93.0`, `19300`, `1`.

3. Start the app with `debug = true` (or `{ library = ..., fontPath = "C:/Windows/Fonts/segoeui.ttf", fontSize = 16 }`) and press **F3**.

## Updating Dear ImGui later

Fetch another tag (`git -C imgui checkout v1.93.1`, or clone the new tag) and run the same compiler command again. Nothing else changes: flag values (`ImGuiWindowFlags_*` ...) are not hard-coded in Luau, the
library hands them over by name at start-up (`imgui.WindowFlags.NoTitleBar`, `imgui.Cond.FirstUseEver`, ...), so renumbering inside ImGui is harmless. What can break a *compile* is ImGui renaming or removing a function the wrapper
calls; the compiler error then points at the exact line of `vkui_imgui.cpp` (all ImGui calls are one-liners at the bottom of the file).

Build options (all optional):

| Option | Effect |
| --- | --- |
| `-DIMGUI_DISABLE_DEMO_WINDOWS` | leave out `ShowDemoWindow` (smaller DLL; the ImGui panel's Demo checkbox then does nothing useful) |
| `-DVKUI_NO_UNITY` | don't include ImGui's `.cpp` files from the wrapper; add `<IMGUI>/imgui.cpp <IMGUI>/imgui_draw.cpp <IMGUI>/imgui_tables.cpp <IMGUI>/imgui_widgets.cpp <IMGUI>/imgui_demo.cpp` to the same command (ImGui's own assertions are then the default ones and abort the process) |
| `-DIMGUI_USE_WCHAR32` | 32-bit characters, so emoji / non-BMP glyphs work (needs a font that has them) |

## How it fits together (short)

* `vkui_imgui.cpp` exports a **flat C API** (`vk_*` functions taking ints, floats and pointers only), so zune.ffi calls it directly: no `ImVec2` by value, no struct layouts to guess.
* After each ImGui frame it flattens the draw lists into one triangle-list vertex array (20 bytes per vertex, the same layout as vkui's UI vertices) plus a short command list; `libs/luau/framework/ui/imgui/init.luau` copies the vertices once
  and issues one `renderer:setClipRect` + `renderer:triangles` per command.
* ImGui 1.92+ manages its font texture itself (creates, grows and updates it as glyphs appear). The wrapper hands those *texture requests* to `libs/luau/framework/ui/imgui/init.luau`, which answers them with `renderer:createTexture` / `updateTexture`.
  On 1.91.x the single font atlas is uploaded once instead.
* Failed ImGui assertions don't abort the process; they are logged once as `imgui: assertion failed: ...`. ImGui's own error recovery (a forgotten `End()` and the like) also shows a tooltip in the overlay.
* To expose another ImGui function: add a `VK_API` one-liner in `vkui_imgui.cpp`, a `def("name", "vk_name", returns, { args })` line in `libs/luau/framework/ui/imgui/native.luau`, and (if you want a nice method) a function on `Context` in `libs/luau/framework/ui/imgui/init.luau`.
  If you change the C side incompatibly, bump `VKUI_WRAPPER_API_VERSION` in the `.cpp` and `native.API_VERSION` in `native.luau`; a mismatching DLL then fails with a clear message instead of misbehaving.

## Troubleshooting

| Message / symptom | Cause / fix |
| --- | --- |
| `imgui: could not load the vkui_imgui library` | wrong name or folder (see "Use it"), 32-bit vs 64-bit mismatch, or a missing dependency DLL (rebuild with the static flags above; on Linux check `ldd libvkui_imgui.so`) |
| `... is not the wrapper this Luau code needs (missing: ...)` or `wrapper API version N` | the DLL is older than `libs/luau/framework/ui/imgui/native.luau`; rebuild it from the `vkui_imgui.cpp` that came with these Luau files |
| `imgui: could not load the font ...` | `fontPath` is wrong (relative paths are relative to the working directory); ImGui's built-in font is used instead |
| `imgui: assertion failed: ...` | something in ImGui was misused (the text names the check); the app keeps running. Report it with the line if it comes from the overlay itself |
| the ImGui demo window is cut off / looks incomplete | the renderer's vertex budget ran out: Renderer panel -> "vertices dropped"; raise `renderer = { maxVertices = 262144 }` in `createApp` |
| `#error "vkui_imgui needs Dear ImGui 1.91.2 or newer"` | use a newer ImGui tag |
