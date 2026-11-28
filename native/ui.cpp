// The game's UI in both eyes.
//
// Everything the game shows in Slate over the 3D view (UMG HUD, menus, fades, tooltips) lives
// under one widget, the viewport's SGameLayerManager. Its OnPaint is tiny:
//     OutDrawElements.SetIsInGameLayer(true);
//     int32 Layer = SCompoundWidget::OnPaint(Args, AllottedGeometry, ...);
//     OutDrawElements.SetIsInGameLayer(false);
// While 3D is on, the hook paints it twice, each time with the incoming geometry's render
// transform squeezed to half width and moved into one half of the screen. Layout is untouched
// (render transforms only change where things are drawn), so the game's UI logic sees the same
// full-screen layout as without 3D, and each half shows the whole UI, squeezed like the scene.
// The 3D view itself is drawn by SViewport, outside this widget, so it is not affected.

#include "sbs3d.h"
#include <atomic>
#include <cstdio>
#include <cmath>

namespace {

// FGeometry in this engine build (5.4, same layout as 5.2; LWC: Slate stays in float).
struct Geometry {
    float sizeX, sizeY;            // Size (local)
    float scale;                   // Scale (layout, absolute)
    float absX, absY;              // AbsolutePosition
    float posX, posY;              // Position (relative to parent)
    float m00, m01, m10, m11;      // AccumulatedRenderTransform: 2x2 matrix (row vectors)
    float tx, ty;                  //                             translation
    uint8_t flags;                 // bit 0: bHasRenderTransform
    uint8_t pad[3];
};
static_assert(sizeof(Geometry) == 0x38, "FGeometry size");

// FSlateRect (absolute window coordinates).
struct Rect { float left, top, right, bottom; };

using FnPaint = int (*)(const void* self, const void* args, const Geometry* geom, const void* cullingRect,
                        void* outDrawElements, int layerId, const void* widgetStyle, bool parentEnabled);
FnPaint origPaint = nullptr;
bool ready = false;
std::atomic<bool> on{false};
std::atomic<float> depth{0};
std::atomic<uint64_t> paints{0};
bool loggedGeometry = false, loggedImplausible = false;

bool Plausible(const Geometry* g)
{
    auto ok = [](float v, float lo, float hi) { return std::isfinite(v) && v >= lo && v <= hi; };
    return ok(g->sizeX, 16, 32768) && ok(g->sizeY, 16, 32768) && ok(g->scale, 0.05f, 16)
        && ok(g->m00, 0.05f, 16) && ok(g->m11, 0.05f, 16)
        && std::fabs(g->m01) < 1e-4f && std::fabs(g->m10) < 1e-4f
        && ok(g->tx, -65536, 65536) && ok(g->ty, -65536, 65536);
}

int Hk_Paint(const void* self, const void* args, const Geometry* geom, const void* cull,
             void* out, int layerId, const void* style, bool parentEnabled)
{
    paints.fetch_add(1, std::memory_order_relaxed);
    if (!on.load(std::memory_order_relaxed))
        return origPaint(self, args, geom, cull, out, layerId, style, parentEnabled);

    if (!loggedGeometry) {
        loggedGeometry = true;
        Log("UI geometry: size %.1fx%.1f scale %.3f abs %.1f,%.1f pos %.1f,%.1f M [%.3f %.3f; %.3f %.3f] T %.1f,%.1f flags %02x",
            geom->sizeX, geom->sizeY, geom->scale, geom->absX, geom->absY, geom->posX, geom->posY,
            geom->m00, geom->m01, geom->m10, geom->m11, geom->tx, geom->ty, geom->flags);
    }
    if (!Plausible(geom)) {
        if (!loggedImplausible) { loggedImplausible = true; Log("UI geometry not as expected, drawing the UI once"); }
        return origPaint(self, args, geom, cull, out, layerId, style, parentEnabled);
    }

    const float halfW = geom->sizeX * geom->m00 * 0.5f;    // half the layer's width, in window pixels
    const float shift = depth.load(std::memory_order_relaxed) * halfW;  // + = UI in front of the screen
    int result = layerId;
    for (int eye = 0; eye < 2; eye++) {
        Geometry g = *geom;
        g.m00 *= 0.5f;
        g.m10 *= 0.5f;
        g.tx = geom->tx + eye * halfW + (eye == 0 ? shift : -shift);
        g.flags |= 1;
        // Cull to this eye's half: widgets parked off-screen (sliding hint boxes, etc.) would
        // otherwise land, squeezed, in the other eye's half.
        Rect c = *(const Rect*)cull;
        const float x0 = geom->tx + eye * halfW, x1 = x0 + halfW;
        if (c.left < x0) c.left = x0;
        if (c.right > x1) c.right = x1;
        int r = origPaint(self, args, &g, &c, out, layerId, style, parentEnabled);
        if (r > result) result = r;
    }
    return result;
}

// Vtable slot holding the function that starts at fn (searched in the image's read-only data).
void** FindVtableSlot(void* fn)
{
    void** hit = nullptr;
    for (auto p = (void**)g_exe.rdata; p < (void**)(g_exe.rdata + g_exe.rdataSize); p++) {
        if (*p == fn) { if (hit) return nullptr; hit = p; }
    }
    return hit;
}

} // namespace

bool UI_Init(char* err, size_t errLen)
{
    if (ready) return true;
    if (!g_exe.rdata) { snprintf(err, errLen, "no .rdata"); return false; }
    // SGameLayerManager::OnPaint:
    //   mov r14,[rsp+70h] ; mov rsi,rdx ; mov rbp,rcx ; mov dl,1 ; mov rcx,r14 ; mov rbx,r9 ; mov rdi,r8
    //   call FSlateWindowElementList::SetIsInGameLayer ; movzx eax, byte [rsp+88h] ...
    const char* pat = "4C 8B 74 24 70 48 8B F2 48 8B E9 B2 01 49 8B CE 49 8B D9 49 8B F8 E8 ?? ?? ?? ?? 0F B6 84 24 88 00 00 00";
    uint8_t* hit = FindPattern(pat);
    if (!hit || FindPattern(pat, hit + 1)) { snprintf(err, errLen, "game layer paint %s", hit ? "ambiguous" : "not found"); return false; }
    uint8_t* fn = FunctionStart(hit);
    if (!fn || hit - fn > 0x30) { snprintf(err, errLen, "game layer paint start not found"); return false; }
    void** slot = FindVtableSlot(fn);
    if (!slot) { snprintf(err, errLen, "game layer vtable slot not found"); return false; }
    origPaint = (FnPaint)fn;
    if (!PatchPointer(slot, (void*)&Hk_Paint, nullptr)) { snprintf(err, errLen, "VirtualProtect failed"); return false; }
    ready = true;
    Log("UI: hooked SGameLayerManager::OnPaint +%llx (slot at +%llx)",
        (unsigned long long)(fn - g_exe.base), (unsigned long long)((uint8_t*)slot - g_exe.base));
    return true;
}

bool UI_Ready() { return ready; }
void UI_Set(bool v, double d) { on = v && ready; depth = (float)d; }
uint64_t UI_Paints() { return paints.load(); }
