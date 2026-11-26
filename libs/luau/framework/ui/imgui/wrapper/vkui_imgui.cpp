// vkui_imgui.cpp - flat C wrapper around Dear ImGui (1.91.2 and newer; written for 1.92 / 1.93) for the vkui Luau binding (imgui/native.luau).
//
// Why a wrapper and not cimgui: every function here takes only integers, floats and pointers (no ImVec2 / ImVec4 by value, no structs whose layout
// moves between ImGui versions), so zune.ffi can call all of it on every platform. The wrapper also does the two things that are painful from Luau:
//   * geometry: vk_build() flattens the indexed draw lists into ONE non-indexed triangle-list vertex array (20 bytes per vertex: x y u v f32, RGBA u8,
//     the layout of the vkui renderer) plus a small command array (clip rect, first vertex, vertex count, texture id), so Luau reads it in two calls;
//   * textures: ImGui 1.92+ asks the backend to create / update / destroy its font texture(s) (ImTextureData). vk_render() collects those requests,
//     Luau answers them with vk_texture_*(). Older ImGui (1.91.x) just has one font atlas, which is handed to Luau as a "create" request.
//
// Build: see imgui/BUILD.md. It is a "unity" build: this file #includes the ImGui sources, so the only thing you compile is this file with -I<imgui dir>.
// Everything here is untested on real hardware (written against the ImGui headers and smoke-tested with a fake backend only).

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <float.h>
#include <vector>

#define VKUI_WRAPPER_API_VERSION 1

// Asserts: log them (vk_last_error / vk_error_count) and carry on instead of aborting the whole Zune process. ImGui's own error recovery
// (io.ConfigErrorRecovery) repairs most misuse (a missing End(), ...) and shows it in a tooltip.
static char g_errorText[512];
static int g_errorCount = 0;
static void vk_assert_failed(const char* expr, const char* file, int line)
{
    snprintf(g_errorText, sizeof(g_errorText), "%s (%s:%d)", expr, file, line);
    g_errorCount++;
    fprintf(stderr, "[vkui_imgui] ImGui assertion failed: %s\n", g_errorText);
}
#define IM_ASSERT(_EXPR) do { if (!(_EXPR)) vk_assert_failed(#_EXPR, __FILE__, __LINE__); } while (0)

#ifndef VKUI_NO_UNITY
#include "imgui.cpp"
#include "imgui_draw.cpp"
#include "imgui_tables.cpp"
#include "imgui_widgets.cpp"
#include "imgui_demo.cpp"
#else
#include "imgui.h"
#endif
#include "imgui_internal.h" // ImFileOpen

#if IMGUI_VERSION_NUM < 19102
#error "vkui_imgui needs Dear ImGui 1.91.2 or newer"
#endif

#ifdef _WIN32
#define VK_API extern "C" __declspec(dllexport)
#else
#define VK_API extern "C" __attribute__((visibility("default")))
#endif

#define VK_TEXID(x) ((ImTextureID)(uintptr_t)(x))

// Flag / enum values are NOT hard-coded in Luau (ImGui renumbers them between versions, e.g. ImGuiWindowFlags_NoNav moved in 1.92): the binding asks for
// them by name through vk_constant_count / vk_constant_name / vk_constant_value ("WindowFlags.NoTitleBar", "Cond.FirstUseEver", ...).
struct Constant
{
    const char* name;
    int value;
};
#define VK_C(group, name) { #group "." #name, (int)ImGui##group##_##name }
static const Constant kConstants[] = {
    VK_C(WindowFlags, None), VK_C(WindowFlags, NoTitleBar), VK_C(WindowFlags, NoResize), VK_C(WindowFlags, NoMove), VK_C(WindowFlags, NoScrollbar),
    VK_C(WindowFlags, NoScrollWithMouse), VK_C(WindowFlags, NoCollapse), VK_C(WindowFlags, AlwaysAutoResize), VK_C(WindowFlags, NoBackground),
    VK_C(WindowFlags, NoSavedSettings), VK_C(WindowFlags, NoMouseInputs), VK_C(WindowFlags, HorizontalScrollbar), VK_C(WindowFlags, NoFocusOnAppearing),
    VK_C(WindowFlags, NoBringToFrontOnFocus), VK_C(WindowFlags, NoNavInputs), VK_C(WindowFlags, NoNavFocus), VK_C(WindowFlags, NoNav),
    VK_C(WindowFlags, NoDecoration), VK_C(WindowFlags, NoInputs),
    VK_C(TreeNodeFlags, None), VK_C(TreeNodeFlags, Selected), VK_C(TreeNodeFlags, Framed), VK_C(TreeNodeFlags, DefaultOpen),
    VK_C(TreeNodeFlags, OpenOnArrow), VK_C(TreeNodeFlags, OpenOnDoubleClick), VK_C(TreeNodeFlags, Leaf), VK_C(TreeNodeFlags, Bullet),
    VK_C(TreeNodeFlags, SpanAvailWidth), VK_C(TreeNodeFlags, SpanFullWidth),
    VK_C(TableFlags, None), VK_C(TableFlags, Resizable), VK_C(TableFlags, Reorderable), VK_C(TableFlags, Hideable), VK_C(TableFlags, Sortable),
    VK_C(TableFlags, RowBg), VK_C(TableFlags, BordersInnerH), VK_C(TableFlags, BordersOuterH), VK_C(TableFlags, BordersInnerV),
    VK_C(TableFlags, BordersOuterV), VK_C(TableFlags, BordersH), VK_C(TableFlags, BordersV), VK_C(TableFlags, BordersInner),
    VK_C(TableFlags, BordersOuter), VK_C(TableFlags, Borders), VK_C(TableFlags, SizingFixedFit), VK_C(TableFlags, SizingStretchProp),
    VK_C(TableFlags, ScrollX), VK_C(TableFlags, ScrollY),
    VK_C(TableColumnFlags, None), VK_C(TableColumnFlags, WidthStretch), VK_C(TableColumnFlags, WidthFixed), VK_C(TableColumnFlags, NoResize),
    VK_C(InputTextFlags, None), VK_C(InputTextFlags, EnterReturnsTrue), VK_C(InputTextFlags, ReadOnly), VK_C(InputTextFlags, Password),
    VK_C(SelectableFlags, None), VK_C(SelectableFlags, SpanAllColumns), VK_C(SelectableFlags, AllowDoubleClick),
    VK_C(ColorEditFlags, None), VK_C(ColorEditFlags, NoAlpha), VK_C(ColorEditFlags, NoInputs), VK_C(ColorEditFlags, AlphaBar),
    VK_C(Cond, Always), VK_C(Cond, Once), VK_C(Cond, FirstUseEver), VK_C(Cond, Appearing),
    VK_C(Col, Text), VK_C(Col, TextDisabled), VK_C(Col, WindowBg), VK_C(Col, Button), VK_C(Col, ButtonHovered), VK_C(Col, ButtonActive),
    VK_C(Col, FrameBg), VK_C(Col, Header), VK_C(Col, HeaderHovered), VK_C(Col, HeaderActive), VK_C(Col, TitleBg), VK_C(Col, TitleBgActive),
    VK_C(Col, Border), VK_C(Col, PlotLines), VK_C(Col, PlotHistogram),
};

namespace
{
struct Command
{
    float x1, y1, x2, y2; // clip rect, framebuffer pixels
    int first;            // first vertex
    int count;            // vertex count (multiple of 3)
    unsigned int tex;     // texture id given to vk_texture_done(), or to vk_image()
    unsigned int pad;
};
static_assert(sizeof(Command) == 32, "Command layout");
static_assert(sizeof(ImDrawVert) == 20, "ImDrawVert is expected to be 20 bytes (pos, uv, col) like the vkui UI vertex");

struct TextureRequest
{
#ifdef IMGUI_HAS_TEXTURES
    ImTextureData* data;
#else
    void* data;      // unused: ImGui before 1.92 has just one font atlas
#endif
    int kind;            // 0 create, 1 update, 2 destroy
    int legacyW, legacyH;
    const unsigned char* legacyPixels;
};

ImGuiContext* g_context = nullptr;
std::vector<ImDrawVert> g_vertices;
std::vector<Command> g_commands;
std::vector<TextureRequest> g_requests;
std::vector<unsigned char> g_stage;
char g_iniPath[512];
#ifndef IMGUI_HAS_TEXTURES
bool g_legacyUpload = false;
#endif

ImGuiKey mapKey(int k)
{
    if (k >= 65 && k <= 90) return (ImGuiKey)(ImGuiKey_A + (k - 65));
    if (k >= 48 && k <= 57) return (ImGuiKey)(ImGuiKey_0 + (k - 48));
    if (k >= 290 && k <= 301) return (ImGuiKey)(ImGuiKey_F1 + (k - 290));
    if (k >= 320 && k <= 329) return (ImGuiKey)(ImGuiKey_Keypad0 + (k - 320));
    switch (k)
    {
    case 32: return ImGuiKey_Space;
    case 39: return ImGuiKey_Apostrophe;
    case 44: return ImGuiKey_Comma;
    case 45: return ImGuiKey_Minus;
    case 46: return ImGuiKey_Period;
    case 47: return ImGuiKey_Slash;
    case 59: return ImGuiKey_Semicolon;
    case 61: return ImGuiKey_Equal;
    case 91: return ImGuiKey_LeftBracket;
    case 92: return ImGuiKey_Backslash;
    case 93: return ImGuiKey_RightBracket;
    case 96: return ImGuiKey_GraveAccent;
    case 256: return ImGuiKey_Escape;
    case 257: return ImGuiKey_Enter;
    case 258: return ImGuiKey_Tab;
    case 259: return ImGuiKey_Backspace;
    case 260: return ImGuiKey_Insert;
    case 261: return ImGuiKey_Delete;
    case 262: return ImGuiKey_RightArrow;
    case 263: return ImGuiKey_LeftArrow;
    case 264: return ImGuiKey_DownArrow;
    case 265: return ImGuiKey_UpArrow;
    case 266: return ImGuiKey_PageUp;
    case 267: return ImGuiKey_PageDown;
    case 268: return ImGuiKey_Home;
    case 269: return ImGuiKey_End;
    case 280: return ImGuiKey_CapsLock;
    case 281: return ImGuiKey_ScrollLock;
    case 282: return ImGuiKey_NumLock;
    case 283: return ImGuiKey_PrintScreen;
    case 284: return ImGuiKey_Pause;
    case 330: return ImGuiKey_KeypadDecimal;
    case 331: return ImGuiKey_KeypadDivide;
    case 332: return ImGuiKey_KeypadMultiply;
    case 333: return ImGuiKey_KeypadSubtract;
    case 334: return ImGuiKey_KeypadAdd;
    case 335: return ImGuiKey_KeypadEnter;
    case 336: return ImGuiKey_KeypadEqual;
    case 340: return ImGuiKey_LeftShift;
    case 341: return ImGuiKey_LeftCtrl;
    case 342: return ImGuiKey_LeftAlt;
    case 343: return ImGuiKey_LeftSuper;
    case 344: return ImGuiKey_RightShift;
    case 345: return ImGuiKey_RightCtrl;
    case 346: return ImGuiKey_RightAlt;
    case 347: return ImGuiKey_RightSuper;
    case 348: return ImGuiKey_Menu;
    default: return ImGuiKey_None;
    }
}

inline ImVec2 V2(float x, float y) { return ImVec2(x, y); }
inline ImVec4 V4(float r, float g, float b, float a) { return ImVec4(r, g, b, a); }
} // namespace

// ---------------------------------------------------------------------------------------------------------------------------------------------
// lifecycle
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API int vk_api_version(void) { return VKUI_WRAPPER_API_VERSION; }
VK_API int vk_imgui_version_num(void) { return IMGUI_VERSION_NUM; }
VK_API const char* vk_imgui_version(void) { return IMGUI_VERSION; }
VK_API int vk_error_count(void) { return g_errorCount; }
VK_API int vk_constant_count(void) { return (int)(sizeof(kConstants) / sizeof(kConstants[0])); }
VK_API const char* vk_constant_name(int i) { return (i >= 0 && i < vk_constant_count()) ? kConstants[i].name : nullptr; }
VK_API int vk_constant_value(int i) { return (i >= 0 && i < vk_constant_count()) ? kConstants[i].value : 0; }
VK_API const char* vk_last_error(void) { return g_errorText; }

// Creates the context. fontPath: .ttf / .otf (NULL or "" = ImGui's built-in font), fontSize in pixels (<= 0: 15), iniPath: where ImGui keeps window
// positions (NULL or "" = do not save). Returns 0 on failure, 1 on success, 2 when the font file could not be loaded (built-in font used).
VK_API int vk_init(const char* fontPath, float fontSize, const char* iniPath)
{
    if (g_context != nullptr)
        return 1;
    IMGUI_CHECKVERSION();
    g_context = ImGui::CreateContext();
    if (g_context == nullptr)
        return 0;
    ImGuiIO& io = ImGui::GetIO();
    io.LogFilename = nullptr;
    if (iniPath != nullptr && iniPath[0] != 0)
    {
        snprintf(g_iniPath, sizeof(g_iniPath), "%s", iniPath);
        io.IniFilename = g_iniPath;
    }
    else
        io.IniFilename = nullptr;
    io.ConfigFlags |= ImGuiConfigFlags_NoMouseCursorChange;
    io.BackendPlatformName = "vkui";
    io.BackendRendererName = "vkui_imgui";
    io.BackendFlags |= ImGuiBackendFlags_RendererHasVtxOffset;
#ifdef IMGUI_HAS_TEXTURES
    io.BackendFlags |= ImGuiBackendFlags_RendererHasTextures;
#endif
    // misuse (a forgotten End(), ...) is repaired by ImGui and reported in a tooltip + the debug log instead of asserting
    io.ConfigErrorRecovery = true;
    io.ConfigErrorRecoveryEnableAssert = false;
    io.ConfigErrorRecoveryEnableDebugLog = true;
    io.ConfigErrorRecoveryEnableTooltip = true;

    const float size = fontSize > 0.0f ? fontSize : 15.0f;
    int result = 1;
    bool fontAdded = false;
    if (fontPath != nullptr && fontPath[0] != 0)
    {
        FILE* probe = ImFileOpen(fontPath, "rb"); // AddFontFromFileTTF asserts on a missing file, so look first
        if (probe != nullptr)
        {
            fclose(probe);
            fontAdded = io.Fonts->AddFontFromFileTTF(fontPath, size) != nullptr;
        }
        if (!fontAdded)
            result = 2;
    }
    if (!fontAdded)
    {
        ImFontConfig cfg;
        cfg.SizePixels = size;
        io.Fonts->AddFontDefault(&cfg);
    }
    ImGui::StyleColorsDark();

#ifndef IMGUI_HAS_TEXTURES
    // ImGui 1.91: the atlas has to be built before the first NewFrame; its pixels go to Luau as a "create" request on the first vk_render()
    unsigned char* pixels = nullptr;
    int w = 0, h = 0;
    io.Fonts->GetTexDataAsRGBA32(&pixels, &w, &h);
    io.Fonts->SetTexID(VK_TEXID(1)); // draw commands copy the id when they are recorded, so it has to be known before the first frame
    g_legacyUpload = true;
#endif
    return result;
}

VK_API void vk_shutdown(void)
{
    if (g_context == nullptr)
        return;
#ifdef IMGUI_HAS_TEXTURES
    ImGuiIO& io = ImGui::GetIO();
    for (ImTextureData* tex : ImGui::GetPlatformIO().Textures)
        if (tex->RefCount == 1)
        {
            tex->SetTexID(ImTextureID_Invalid);
            tex->SetStatus(ImTextureStatus_Destroyed);
        }
    io.BackendFlags &= ~ImGuiBackendFlags_RendererHasTextures;
#endif
    ImGui::DestroyContext(g_context);
    g_context = nullptr;
    g_vertices.clear();
    g_commands.clear();
    g_requests.clear();
}

// UI scale (DPI): 1.0 = the size given to vk_init.
VK_API void vk_set_scale(float scale)
{
#ifdef IMGUI_HAS_TEXTURES
    ImGui::GetStyle().FontScaleMain = scale;
#else
    ImGui::GetIO().FontGlobalScale = scale;
#endif
}

VK_API void vk_style_dark(void) { ImGui::StyleColorsDark(); }
VK_API void vk_style_light(void) { ImGui::StyleColorsLight(); }
VK_API void vk_style_classic(void) { ImGui::StyleColorsClassic(); }

// ---------------------------------------------------------------------------------------------------------------------------------------------
// input (GLFW key codes; the mouse position goes with vk_new_frame)
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API void vk_mouse_button(int button, int down) { ImGui::GetIO().AddMouseButtonEvent(button, down != 0); }
VK_API void vk_mouse_wheel(float dx, float dy) { ImGui::GetIO().AddMouseWheelEvent(dx, dy); }
VK_API void vk_char(unsigned int codepoint) { ImGui::GetIO().AddInputCharacter(codepoint); }
VK_API void vk_focus(int focused) { ImGui::GetIO().AddFocusEvent(focused != 0); }
VK_API void vk_key(int glfwKey, int down)
{
    const ImGuiKey key = mapKey(glfwKey);
    if (key != ImGuiKey_None)
        ImGui::GetIO().AddKeyEvent(key, down != 0);
}

// ---------------------------------------------------------------------------------------------------------------------------------------------
// frame
// ---------------------------------------------------------------------------------------------------------------------------------------------

// width / height: display size in the pixels you draw in. mouseX / mouseY: cursor in the same pixels (<= -1e30: no cursor in the window).
VK_API void vk_new_frame(float width, float height, float dt, float mouseX, float mouseY)
{
    ImGuiIO& io = ImGui::GetIO();
    io.DisplaySize = ImVec2(width, height);
    io.DeltaTime = dt > 1e-5f ? dt : 1e-5f;
    if (mouseX <= -1e30f || mouseY <= -1e30f)
        io.AddMousePosEvent(-FLT_MAX, -FLT_MAX);
    else
        io.AddMousePosEvent(mouseX, mouseY);
    ImGui::NewFrame();
}

VK_API int vk_want_mouse(void) { return ImGui::GetIO().WantCaptureMouse ? 1 : 0; }
VK_API int vk_want_keyboard(void) { return ImGui::GetIO().WantCaptureKeyboard ? 1 : 0; }
VK_API int vk_want_text_input(void) { return ImGui::GetIO().WantTextInput ? 1 : 0; }
VK_API float vk_framerate(void) { return ImGui::GetIO().Framerate; }

// Ends the frame and collects the texture requests (see vk_texture_*). Returns how many there are.
VK_API int vk_render(void)
{
    ImGui::Render();
    g_requests.clear();
#ifdef IMGUI_HAS_TEXTURES
    ImDrawData* data = ImGui::GetDrawData();
    ImVector<ImTextureData*>* list = (data != nullptr && data->Textures != nullptr) ? data->Textures : &ImGui::GetPlatformIO().Textures;
    for (ImTextureData* tex : *list)
    {
        TextureRequest req = { tex, -1, 0, 0, nullptr };
        if (tex->Status == ImTextureStatus_WantCreate)
            req.kind = 0;
        else if (tex->Status == ImTextureStatus_WantUpdates)
            req.kind = 1;
        else if (tex->Status == ImTextureStatus_WantDestroy)
            req.kind = 2;
        if (req.kind >= 0)
            g_requests.push_back(req);
    }
#else
    if (g_legacyUpload)
    {
        unsigned char* pixels = nullptr;
        int w = 0, h = 0;
        ImGui::GetIO().Fonts->GetTexDataAsRGBA32(&pixels, &w, &h);
        TextureRequest req = { nullptr, 0, w, h, pixels };
        g_requests.push_back(req);
    }
#endif
    return (int)g_requests.size();
}

// ---------------------------------------------------------------------------------------------------------------------------------------------
// textures
//   n = vk_render(); for i in 0 .. n-1: vk_texture_info(i, out); create / update / destroy the GPU texture; vk_texture_done(i, id)
// ---------------------------------------------------------------------------------------------------------------------------------------------

// out: 12 ints: [0] unique id of the ImGui texture, [1] kind (0 create, 1 update, 2 destroy), [2] width, [3] height, [4..7] x y w h of the part to
// upload (create: the whole texture), [8] frames the texture was unused (destroy), [9] texture id it already has: given earlier by vk_texture_done
// (update, destroy), or non-zero on a create request when the id is fixed in advance (ImGui before 1.92: 1, use that id for the texture you create).
VK_API int vk_texture_info(int index, int* out)
{
    if (index < 0 || index >= (int)g_requests.size())
        return 0;
    const TextureRequest& r = g_requests[index];
    memset(out, 0, 12 * sizeof(int));
    out[1] = r.kind;
#ifdef IMGUI_HAS_TEXTURES
    ImTextureData* t = r.data;
    out[0] = t->UniqueID;
    out[2] = t->Width;
    out[3] = t->Height;
    if (r.kind == 1 && t->UpdateRect.w > 0 && t->UpdateRect.h > 0)
    {
        out[4] = t->UpdateRect.x;
        out[5] = t->UpdateRect.y;
        out[6] = t->UpdateRect.w;
        out[7] = t->UpdateRect.h;
    }
    else
    {
        out[6] = t->Width;
        out[7] = t->Height;
    }
    out[8] = t->UnusedFrames;
    out[9] = (int)(uintptr_t)t->TexID;
#else
    out[0] = 1;
    out[2] = r.legacyW;
    out[3] = r.legacyH;
    out[6] = r.legacyW;
    out[7] = r.legacyH;
    out[9] = 1;
#endif
    return 1;
}

// RGBA8 pixels (tightly packed w*h*4 bytes, valid until the next call) of a rectangle of the texture; an alpha-only texture becomes white + alpha.
VK_API const unsigned char* vk_texture_pixels(int index, int x, int y, int w, int h)
{
    if (index < 0 || index >= (int)g_requests.size() || w <= 0 || h <= 0)
        return nullptr;
    const TextureRequest& r = g_requests[index];
    g_stage.resize((size_t)w * (size_t)h * 4);
#ifdef IMGUI_HAS_TEXTURES
    ImTextureData* t = r.data;
    if (t->Pixels == nullptr || x < 0 || y < 0 || x + w > t->Width || y + h > t->Height)
        return nullptr;
    for (int row = 0; row < h; row++)
    {
        unsigned char* dst = &g_stage[(size_t)row * w * 4];
        const unsigned char* src = (const unsigned char*)t->GetPixelsAt(x, y + row);
        if (t->Format == ImTextureFormat_Alpha8)
            for (int col = 0; col < w; col++)
            {
                dst[col * 4 + 0] = dst[col * 4 + 1] = dst[col * 4 + 2] = 255;
                dst[col * 4 + 3] = src[col];
            }
        else
            memcpy(dst, src, (size_t)w * 4);
    }
#else
    if (r.legacyPixels == nullptr || x < 0 || y < 0 || x + w > r.legacyW || y + h > r.legacyH)
        return nullptr;
    for (int row = 0; row < h; row++)
        memcpy(&g_stage[(size_t)row * w * 4], r.legacyPixels + ((size_t)(y + row) * r.legacyW + x) * 4, (size_t)w * 4);
#endif
    return g_stage.data();
}

// Tells ImGui the request was handled. create: id = your texture id (non-zero; it comes back in the draw commands, ignored when vk_texture_info
// reported a fixed id); update / destroy: id is ignored.
VK_API void vk_texture_done(int index, unsigned int id)
{
    if (index < 0 || index >= (int)g_requests.size())
        return;
    const TextureRequest& r = g_requests[index];
#ifdef IMGUI_HAS_TEXTURES
    ImTextureData* t = r.data;
    if (r.kind == 0)
    {
        t->SetTexID(VK_TEXID(id));
        t->SetStatus(ImTextureStatus_OK);
    }
    else if (r.kind == 1)
        t->SetStatus(ImTextureStatus_OK);
    else
    {
        t->SetTexID(ImTextureID_Invalid);
        t->SetStatus(ImTextureStatus_Destroyed);
    }
#else
    (void)id; // the font texture id was fixed in vk_init
    if (r.kind == 0)
        g_legacyUpload = false;
#endif
}

// ---------------------------------------------------------------------------------------------------------------------------------------------
// geometry (call after vk_render() and after the texture requests were answered)
// ---------------------------------------------------------------------------------------------------------------------------------------------

// Flattens the draw data. Returns the number of commands; vk_vertices() / vk_vertex_count() / vk_commands() describe the result until the next call.
VK_API int vk_build(void)
{
    g_vertices.clear();
    g_commands.clear();
    ImDrawData* data = ImGui::GetDrawData();
    if (data == nullptr || !data->Valid)
        return 0;
    const ImVec2 off = data->DisplayPos;
    const ImVec2 scale = data->FramebufferScale;
    for (int n = 0; n < data->CmdLists.Size; n++)
    {
        const ImDrawList* list = data->CmdLists[n];
        for (int ci = 0; ci < list->CmdBuffer.Size; ci++)
        {
            const ImDrawCmd& cmd = list->CmdBuffer[ci];
            if (cmd.UserCallback != nullptr || cmd.ElemCount < 3)
                continue;
            Command c;
            c.x1 = (cmd.ClipRect.x - off.x) * scale.x;
            c.y1 = (cmd.ClipRect.y - off.y) * scale.y;
            c.x2 = (cmd.ClipRect.z - off.x) * scale.x;
            c.y2 = (cmd.ClipRect.w - off.y) * scale.y;
            if (c.x2 <= c.x1 || c.y2 <= c.y1)
                continue;
            c.first = (int)g_vertices.size();
            c.count = (int)(cmd.ElemCount / 3) * 3;
            c.tex = (unsigned int)(uintptr_t)cmd.GetTexID();
            c.pad = 0;
            g_vertices.resize(g_vertices.size() + (size_t)c.count);
            ImDrawVert* out = &g_vertices[(size_t)c.first];
            const ImDrawIdx* idx = list->IdxBuffer.Data + cmd.IdxOffset;
            const ImDrawVert* vtx = list->VtxBuffer.Data + cmd.VtxOffset;
            for (int k = 0; k < c.count; k++)
                out[k] = vtx[idx[k]];
            g_commands.push_back(c);
        }
    }
    return (int)g_commands.size();
}

VK_API const void* vk_vertices(void) { return g_vertices.empty() ? nullptr : (const void*)g_vertices.data(); }
VK_API int vk_vertex_count(void) { return (int)g_vertices.size(); }
VK_API const void* vk_commands(void) { return g_commands.empty() ? nullptr : (const void*)g_commands.data(); }

// ---------------------------------------------------------------------------------------------------------------------------------------------
// windows
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API int vk_begin(const char* title, unsigned char* open, int flags) { return ImGui::Begin(title, (bool*)open, flags) ? 1 : 0; }
VK_API void vk_end(void) { ImGui::End(); }
VK_API int vk_begin_child(const char* id, float w, float h, int border, int windowFlags)
{
    return ImGui::BeginChild(id, V2(w, h), border ? ImGuiChildFlags_Borders : 0, windowFlags) ? 1 : 0;
}
VK_API void vk_end_child(void) { ImGui::EndChild(); }
VK_API void vk_set_next_window_pos(float x, float y, int cond) { ImGui::SetNextWindowPos(V2(x, y), cond); }
VK_API void vk_set_next_window_size(float w, float h, int cond) { ImGui::SetNextWindowSize(V2(w, h), cond); }
VK_API void vk_set_next_window_bg_alpha(float alpha) { ImGui::SetNextWindowBgAlpha(alpha); }
VK_API void vk_set_next_item_width(float w) { ImGui::SetNextItemWidth(w); }
VK_API float vk_scroll_y(void) { return ImGui::GetScrollY(); }
VK_API float vk_scroll_max_y(void) { return ImGui::GetScrollMaxY(); }
VK_API void vk_set_scroll_here_y(float ratio) { ImGui::SetScrollHereY(ratio); }

// ---------------------------------------------------------------------------------------------------------------------------------------------
// layout, text
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API void vk_text(const char* text) { ImGui::TextUnformatted(text); }
VK_API void vk_text_colored(const char* text, float r, float g, float b, float a)
{
    ImGui::PushStyleColor(ImGuiCol_Text, V4(r, g, b, a));
    ImGui::TextUnformatted(text);
    ImGui::PopStyleColor();
}
VK_API void vk_text_disabled(const char* text)
{
    ImGui::PushStyleColor(ImGuiCol_Text, ImGui::GetStyleColorVec4(ImGuiCol_TextDisabled));
    ImGui::TextUnformatted(text);
    ImGui::PopStyleColor();
}
VK_API void vk_text_wrapped(const char* text)
{
    ImGui::PushTextWrapPos(0.0f);
    ImGui::TextUnformatted(text);
    ImGui::PopTextWrapPos();
}
VK_API void vk_bullet_text(const char* text)
{
    ImGui::Bullet();
    ImGui::TextUnformatted(text);
}
VK_API void vk_separator(void) { ImGui::Separator(); }
VK_API void vk_separator_text(const char* label) { ImGui::SeparatorText(label); }
VK_API void vk_same_line(float offset, float spacing) { ImGui::SameLine(offset, spacing); }
VK_API void vk_new_line(void) { ImGui::NewLine(); }
VK_API void vk_spacing(void) { ImGui::Spacing(); }
VK_API void vk_indent(float w) { ImGui::Indent(w); }
VK_API void vk_unindent(float w) { ImGui::Unindent(w); }
VK_API void vk_dummy(float w, float h) { ImGui::Dummy(V2(w, h)); }
VK_API void vk_begin_group(void) { ImGui::BeginGroup(); }
VK_API void vk_end_group(void) { ImGui::EndGroup(); }

// ---------------------------------------------------------------------------------------------------------------------------------------------
// widgets (bool* is a pointer to one byte, int* / float* to 4 bytes)
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API int vk_button(const char* label, float w, float h) { return ImGui::Button(label, V2(w, h)) ? 1 : 0; }
VK_API int vk_small_button(const char* label) { return ImGui::SmallButton(label) ? 1 : 0; }
VK_API int vk_checkbox(const char* label, unsigned char* value) { return ImGui::Checkbox(label, (bool*)value) ? 1 : 0; }
VK_API int vk_radio_button(const char* label, int* value, int mine) { return ImGui::RadioButton(label, value, mine) ? 1 : 0; }
VK_API int vk_slider_float(const char* label, float* value, float min, float max, const char* format)
{
    return ImGui::SliderFloat(label, value, min, max, format != nullptr ? format : "%.3f") ? 1 : 0;
}
VK_API int vk_slider_int(const char* label, int* value, int min, int max)
{
    return ImGui::SliderInt(label, value, min, max) ? 1 : 0;
}
VK_API int vk_drag_float(const char* label, float* value, float speed, float min, float max, const char* format)
{
    return ImGui::DragFloat(label, value, speed, min, max, format != nullptr ? format : "%.3f") ? 1 : 0;
}
VK_API int vk_input_text(const char* label, char* buffer, int size, int flags)
{
    return ImGui::InputText(label, buffer, (size_t)size, flags) ? 1 : 0;
}
VK_API int vk_input_float(const char* label, float* value, float step, float stepFast)
{
    return ImGui::InputFloat(label, value, step, stepFast) ? 1 : 0;
}
VK_API int vk_color_edit4(const char* label, float* rgba, int flags) { return ImGui::ColorEdit4(label, rgba, flags) ? 1 : 0; }
// items: "One\0Two\0Three\0\0"
VK_API int vk_combo(const char* label, int* current, const char* items) { return ImGui::Combo(label, current, items) ? 1 : 0; }
VK_API int vk_collapsing_header(const char* label, int flags) { return ImGui::CollapsingHeader(label, flags) ? 1 : 0; }
VK_API int vk_tree_node_ex(const char* label, int flags) { return ImGui::TreeNodeEx(label, flags) ? 1 : 0; }
VK_API void vk_tree_pop(void) { ImGui::TreePop(); }
VK_API int vk_selectable(const char* label, int selected, int flags, float w, float h)
{
    return ImGui::Selectable(label, selected != 0, flags, V2(w, h)) ? 1 : 0;
}
VK_API void vk_plot_lines(const char* label, const float* values, int count, const char* overlay, float scaleMin, float scaleMax, float w, float h)
{
    ImGui::PlotLines(label, values, count, 0, overlay, scaleMin, scaleMax, V2(w, h));
}
VK_API void vk_plot_histogram(const char* label, const float* values, int count, const char* overlay, float scaleMin, float scaleMax, float w, float h)
{
    ImGui::PlotHistogram(label, values, count, 0, overlay, scaleMin, scaleMax, V2(w, h));
}
VK_API void vk_progress_bar(float fraction, float w, float h, const char* overlay) { ImGui::ProgressBar(fraction, V2(w, h), overlay); }
// texture id: the id you gave to vk_texture_done (or any id you resolve yourself when drawing the commands); uv in 0..1
VK_API void vk_image(unsigned int texture, float w, float h, float u0, float v0, float u1, float v1)
{
#ifdef IMGUI_HAS_TEXTURES
    ImGui::Image(ImTextureRef(VK_TEXID(texture)), V2(w, h), V2(u0, v0), V2(u1, v1));
#else
    ImGui::Image(VK_TEXID(texture), V2(w, h), V2(u0, v0), V2(u1, v1));
#endif
}

// ---------------------------------------------------------------------------------------------------------------------------------------------
// ids, style stack, tables, tooltips, queries
// ---------------------------------------------------------------------------------------------------------------------------------------------

VK_API void vk_push_id_str(const char* id) { ImGui::PushID(id); }
VK_API void vk_push_id_int(int id) { ImGui::PushID(id); }
VK_API void vk_pop_id(void) { ImGui::PopID(); }
VK_API void vk_push_style_color(int index, float r, float g, float b, float a) { ImGui::PushStyleColor(index, V4(r, g, b, a)); }
VK_API void vk_pop_style_color(int count) { ImGui::PopStyleColor(count); }

VK_API int vk_begin_table(const char* id, int columns, int flags, float outerW, float outerH)
{
    return ImGui::BeginTable(id, columns, flags, V2(outerW, outerH)) ? 1 : 0;
}
VK_API void vk_end_table(void) { ImGui::EndTable(); }
VK_API void vk_table_setup_column(const char* label, int flags, float width) { ImGui::TableSetupColumn(label, flags, width); }
VK_API void vk_table_setup_scroll_freeze(int cols, int rows) { ImGui::TableSetupScrollFreeze(cols, rows); }
VK_API void vk_table_headers_row(void) { ImGui::TableHeadersRow(); }
VK_API void vk_table_next_row(void) { ImGui::TableNextRow(); }
VK_API int vk_table_next_column(void) { return ImGui::TableNextColumn() ? 1 : 0; }
VK_API int vk_table_set_column_index(int index) { return ImGui::TableSetColumnIndex(index) ? 1 : 0; }

VK_API void vk_set_tooltip(const char* text) { ImGui::SetTooltip("%s", text); }
VK_API void vk_set_item_tooltip(const char* text) { ImGui::SetItemTooltip("%s", text); }
VK_API int vk_is_item_clicked(int button) { return ImGui::IsItemClicked(button) ? 1 : 0; }
VK_API int vk_is_item_hovered(void) { return ImGui::IsItemHovered() ? 1 : 0; }
VK_API int vk_is_item_active(void) { return ImGui::IsItemActive() ? 1 : 0; }
VK_API int vk_is_any_item_active(void) { return ImGui::IsAnyItemActive() ? 1 : 0; }
VK_API int vk_is_any_window_hovered(void) { return ImGui::IsWindowHovered(ImGuiHoveredFlags_AnyWindow) ? 1 : 0; }
VK_API int vk_is_window_focused(void) { return ImGui::IsWindowFocused() ? 1 : 0; }
VK_API float vk_content_avail_x(void) { return ImGui::GetContentRegionAvail().x; }
VK_API float vk_content_avail_y(void) { return ImGui::GetContentRegionAvail().y; }

VK_API void vk_show_metrics(unsigned char* open) { ImGui::ShowMetricsWindow((bool*)open); }
VK_API void vk_show_demo(unsigned char* open) { ImGui::ShowDemoWindow((bool*)open); }
