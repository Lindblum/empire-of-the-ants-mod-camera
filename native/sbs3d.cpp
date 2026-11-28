// sbs3d.dll - native half of the "3D" (half side-by-side stereo) mod for Empire of the Ants.
// Ported from the Squirrel With A Gun mod (UE 5.2); this game runs on UE 5.4.
//
// The game's shipping build still contains the engine's emulated
// stereo device (FFakeStereoRenderingDevice, normally created by -emulatestereo). With it, the
// engine renders both eyes in one frame as two views of one view family, each into its half of
// the screen, with all of its usual features and per-eye temporal history. As shipped it is meant
// for HMD testing: always on once created, parallel eyes (everything in front of the screen), its
// own fixed FOV and a fixed IPD. This DLL:
//   - creates that device if the engine has none (so no command line or ini change is needed);
//   - replaces four of its virtual functions:
//       IsStereoEnabled           -> our on/off switch
//       AdjustViewRect            -> unchanged, but records the full view size (for the aspect)
//       CalculateStereoViewOffset -> eye separation from the mod's settings
//       GetStereoProjectionMatrix -> the game camera's FOV, the full view's aspect (each eye is
//                                    squeezed into its half: half SBS) and an off-axis shift so
//                                    the convergence distance sits at screen depth;
//   - squeezes the game's Slate UI (HUD and menus) into each half, so it appears in both eyes (ui.cpp).
//
// The Lua half (UE4SS) loads this DLL with package.loadlib and calls the exported sbs3d_*
// functions. Arguments and results go through UE4SS's exported LuaMadeSimple::Lua wrappers, whose
// only state is the lua_State* at offset 0.
//
// Everything is located by byte patterns and checked before anything is patched; if the game is
// updated and a pattern no longer matches, init fails with a message and nothing is changed.

#include "sbs3d.h"
#include <cmath>
#include <cstdio>
#include <cstdarg>
#include <cstring>
#include <atomic>

// ---------------------------------------------------------------------------------------------
// Logging (next to the DLL)

static wchar_t g_logPath[MAX_PATH];
static CRITICAL_SECTION g_logLock;

void Log(const char* fmt, ...)
{
    char buf[1024];
    va_list ap; va_start(ap, fmt); vsnprintf(buf, sizeof buf, fmt, ap); va_end(ap);
    EnterCriticalSection(&g_logLock);
    FILE* f = _wfopen(g_logPath, L"a");
    if (f) {
        SYSTEMTIME t; GetLocalTime(&t);
        fprintf(f, "%02d:%02d:%02d.%03d %s\n", t.wHour, t.wMinute, t.wSecond, t.wMilliseconds, buf);
        fclose(f);
    }
    LeaveCriticalSection(&g_logLock);
}

// ---------------------------------------------------------------------------------------------
// Pattern scanning

Module g_exe;

static bool InitModule()
{
    HMODULE h = GetModuleHandleW(nullptr);
    auto dos = (IMAGE_DOS_HEADER*)h;
    auto nt = (IMAGE_NT_HEADERS64*)((uint8_t*)h + dos->e_lfanew);
    g_exe.base = (uint8_t*)h;
    g_exe.size = nt->OptionalHeader.SizeOfImage;
    auto sec = IMAGE_FIRST_SECTION(nt);
    for (int i = 0; i < nt->FileHeader.NumberOfSections; i++, sec++) {
        if (memcmp(sec->Name, ".text", 6) == 0) {
            g_exe.text = g_exe.base + sec->VirtualAddress;
            g_exe.textSize = sec->Misc.VirtualSize;
        } else if (memcmp(sec->Name, ".rdata", 7) == 0) {
            g_exe.rdata = g_exe.base + sec->VirtualAddress;
            g_exe.rdataSize = sec->Misc.VirtualSize & ~(size_t)7;
        }
    }
    return g_exe.text != nullptr;
}

// "48 8D 05 ?? ?? ?? ??" style patterns.
static int ParsePattern(const char* p, uint8_t* bytes, bool* mask, int max)
{
    int n = 0;
    while (*p && n < max) {
        if (*p == ' ') { p++; continue; }
        if (p[0] == '?') { mask[n] = false; bytes[n++] = 0; p += (p[1] == '?') ? 2 : 1; continue; }
        unsigned v; sscanf(p, "%2x", &v); bytes[n] = (uint8_t)v; mask[n++] = true; p += 2;
    }
    return n;
}

uint8_t* FindPattern(const char* pat, uint8_t* from, uint8_t* to, int nth)
{
    uint8_t b[128]; bool m[128];
    int n = ParsePattern(pat, b, m, 128);
    if (!from) from = g_exe.text;
    if (!to) to = g_exe.text + g_exe.textSize;
    // first fixed byte as an anchor for memchr
    int a = 0; while (a < n && !m[a]) a++;
    for (uint8_t* p = from; p + n <= to; p++) {
        p = (uint8_t*)memchr(p + a, b[a], (to - n) - (p + a) + 1 + a);
        if (!p) return nullptr;
        p -= a;
        bool ok = true;
        for (int i = 0; i < n; i++) if (m[i] && p[i] != b[i]) { ok = false; break; }
        if (ok && nth-- == 0) return p;
    }
    return nullptr;
}

int CountPattern(const char* pat, int stopAt)
{
    int c = 0;
    for (uint8_t* p = g_exe.text; (p = FindPattern(pat, p, nullptr)) != nullptr; p++) if (++c >= stopAt) break;
    return c;
}

uint8_t* Rel32(uint8_t* insn, int dispOffset, int insnLen)
{
    return insn + insnLen + *(int32_t*)(insn + dispOffset);
}

// Start of the function containing p, from the exception directory (.pdata), following chained
// unwind info back to the primary entry.
uint8_t* FunctionStart(const void* p)
{
    DWORD64 base = 0;
    auto rf = RtlLookupFunctionEntry((DWORD64)p, &base, nullptr);
    while (rf) {
        auto ui = (const uint8_t*)(base + rf->UnwindInfoAddress);
        uint8_t flags = ui[0] >> 3, codes = ui[2];
        if (!(flags & UNW_FLAG_CHAININFO)) return (uint8_t*)(base + rf->BeginAddress);
        rf = (PRUNTIME_FUNCTION)(ui + 4 + ((codes + 1) & ~1) * 2);
    }
    return nullptr;
}

bool InText(const void* p) { return p >= g_exe.text && p < g_exe.text + g_exe.textSize; }
bool InImage(const void* p) { return p >= g_exe.base && p < g_exe.base + g_exe.size; }

bool PatchPointer(void** where, void* value, void** oldOut)
{
    DWORD old;
    if (!VirtualProtect(where, sizeof(void*), PAGE_READWRITE, &old)) return false;
    if (oldOut) *oldOut = *where;
    *where = value;
    VirtualProtect(where, sizeof(void*), old, &old);
    return true;
}

// ---------------------------------------------------------------------------------------------
// The emulated stereo device

namespace {

// Slots of IStereoRendering in this engine build (5.4), verified in Locate().
enum { SLOT_IS_STEREO_ENABLED = 1, SLOT_ADJUST_VIEW_RECT = 8, SLOT_CALC_OFFSET = 11, SLOT_PROJECTION = 12, SLOT_COUNT = 20 };

struct Found {
    uint8_t* ctor = nullptr;          // FFakeStereoRenderingDevice(int32 Width, int32 Height, int32 NumViews)
    void** vtable = nullptr;
    uint8_t* allocator = nullptr;     // operator new (FMemory::Malloc)
    void* controllerVtable = nullptr; // TSharedPtr reference controller used by InitializeHMDDevice
    int32_t engineDeviceOffset = 0;   // offsetof(UEngine, StereoRenderingDevice)
    const int32_t* resX = nullptr;    // GSystemResolution.ResX / ResY, as the engine passes them
    const int32_t* resY = nullptr;
} F;

using FnAdjust = void (*)(void*, int, int*, int*, uint32_t*, uint32_t*);
using FnOffset = void (*)(void*, int, double*, float, double*);
using FnProj = double* (*)(const void*, double*, int);
using FnBool = bool (*)(const void*);
FnAdjust origAdjust; FnOffset origOffset; FnProj origProj; FnBool origEnabled;

bool g_hooked = false;
std::atomic<bool> g_on{false};
std::atomic<uint32_t> g_fullW{0}, g_fullH{0};
std::atomic<uint64_t> g_queries{0}, g_eyeFrames{0};
void* g_device = nullptr;

// Settings from Lua (written on the game thread, read on the game thread).
struct Params { double fov = 90, convergence = 300, separation = 10; bool swap = false; } P;

bool Hk_IsStereoEnabled(const void* self)
{
    g_device = (void*)self;
    g_queries.fetch_add(1, std::memory_order_relaxed);
    return g_on.load(std::memory_order_relaxed);
}

void Hk_AdjustViewRect(void* self, int viewIndex, int* x, int* y, uint32_t* sizeX, uint32_t* sizeY)
{
    if (viewIndex == 0) { g_fullW = *sizeX; g_fullH = *sizeY; g_eyeFrames.fetch_add(1, std::memory_order_relaxed); }
    origAdjust(self, viewIndex, x, y, sizeX, sizeY);
}

// -1 for the left eye (view 0, the left half), +1 for the right eye.
double EyeSign(int viewIndex) { double s = (viewIndex % 2 == 0) ? -1.0 : 1.0; return P.swap ? -s : s; }

void Hk_CalculateStereoViewOffset(void* self, int viewIndex, double* rot, float worldToMeters, double* loc)
{
    if (viewIndex < 0) return;
    const double d2r = 3.14159265358979323846 / 180.0;
    double sp = sin(rot[0] * d2r), cp = cos(rot[0] * d2r);  // pitch
    double sy = sin(rot[1] * d2r), cy = cos(rot[1] * d2r);  // yaw
    double sr = sin(rot[2] * d2r), cr = cos(rot[2] * d2r);  // roll
    // Y axis (right) of FRotationMatrix
    double rx = sr * sp * cy - cr * sy, ry = sr * sp * sy + cr * cy, rz = -sr * cp;
    double h = EyeSign(viewIndex) * P.separation * 0.5;
    loc[0] += rx * h; loc[1] += ry * h; loc[2] += rz * h;
}

// FMatrix: 4x4 doubles, row-major, row vectors. Reversed-Z infinite perspective as built by the
// original: [0][0]=XS, [1][1]=YS, [2][3]=1, [3][2]=near plane; we keep the near plane.
double* Hk_GetStereoProjectionMatrix(const void* self, double* m, int viewIndex)
{
    origProj(self, m, viewIndex);
    double w = g_fullW, h = g_fullH;
    if (w <= 0 || h <= 0) { w = ((const int32_t*)self)[3]; h = ((const int32_t*)self)[4]; }
    double aspect = (w > 0 && h > 0) ? w / h : 16.0 / 9.0;
    double fov = P.fov > 5 && P.fov < 170 ? P.fov : 90.0;
    double xs = 1.0 / tan(fov * 0.5 * 3.14159265358979323846 / 180.0);
    m[0 * 4 + 0] = xs;
    m[1 * 4 + 1] = xs * aspect;
    // Off-axis: shift each eye's image so a point at the convergence distance, straight ahead,
    // lands on the same pixel in both halves. The left eye (moved left, sign -1) sees that point
    // to the right of its axis, at NDC x = xs*(sep/2)/conv, so its image moves left by as much.
    double conv = P.convergence > 1 ? P.convergence : 1;
    m[2 * 4 + 0] = (viewIndex >= 0) ? EyeSign(viewIndex) * xs * (P.separation * 0.5) / conv : 0.0;
    return m;
}

bool Locate(char* err, size_t errLen)
{
    // UEngine::InitializeHMDDevice, -emulatestereo branch (5.4):
    //   mov ecx,18h ; call operator_new ; mov rcx,rax ; test rax,rax ; je +x
    //   mov eax,[rip+ResX] ; mov r9d,2 ; mov r8d,[rip+ResY] ; cdq ; sub eax,edx ; sar eax,1 ; mov edx,eax
    //   call FFakeStereoRenderingDevice::FFakeStereoRenderingDevice(ResX / 2, ResY, 2)
    //   ... mov ecx,18h ; call operator_new ; ... lea rcx,[rip+controllerVtable] ...
    //   lea rax,[r15+StereoRenderingDevice]
    const char* create = "B9 18 00 00 00 E8 ?? ?? ?? ?? 48 8B C8 48 85 C0 74 ?? 8B 05 ?? ?? ?? ?? 41 B9 02 00 00 00 44 8B 05 ?? ?? ?? ?? 99 2B C2 D1 F8 8B D0 E8";
    uint8_t* c = FindPattern(create);
    if (!c || FindPattern(create, c + 1)) { snprintf(err, errLen, "stereo device creation code not found (%s)", c ? "ambiguous" : "missing"); return false; }
    F.allocator = Rel32(c + 5, 1, 5);
    F.resX = (const int32_t*)Rel32(c + 18, 2, 6);
    F.resY = (const int32_t*)Rel32(c + 30, 3, 7);
    F.ctor = Rel32(c + 44, 1, 5);
    uint8_t* q = FindPattern("48 8D 0D ?? ?? ?? ?? C7 40 08 01 00 00 00 48 89 08", c, c + 0x80);
    uint8_t* e = FindPattern("49 8D 87 ?? ?? 00 00 4C 8D 44 24", c, c + 0x100);
    if (q) F.controllerVtable = Rel32(q, 3, 7);
    if (e) F.engineDeviceOffset = *(int32_t*)(e + 3);
    if (!InText(F.ctor) || !InText(F.allocator) || !InImage(F.resX) || !InImage(F.resY) || !F.controllerVtable
        || F.engineDeviceOffset <= 0 || F.engineDeviceOffset > 0x4000) {
        snprintf(err, errLen, "device creation code not as expected (ctrl %p off %x)", F.controllerVtable, F.engineDeviceOffset);
        return false;
    }

    // The constructor's first store: lea rax,[rip+vtable] ; ... ; mov [rcx],rax
    uint8_t* lea = nullptr;
    for (uint8_t* p = F.ctor; p < F.ctor + 0x40; p++)
        if (p[0] == 0x48 && p[1] == 0x8D && p[2] == 0x05 && FindPattern("48 89 01", p + 7, p + 7 + 16)) { lea = p; break; }
    if (!lea) { snprintf(err, errLen, "stereo device vtable store not found"); return false; }
    F.vtable = (void**)Rel32(lea, 3, 7);
    if (!InImage(F.vtable)) { snprintf(err, errLen, "stereo device vtable not in the image"); return false; }

    // Check the slots we touch look like this build's.
    void** vt = F.vtable;
    for (int i = 0; i < SLOT_COUNT; i++) if (!InText(vt[i])) { snprintf(err, errLen, "vtable slot %d not code", i); return false; }
    auto at = [&](int slot) { return (uint8_t*)vt[slot]; };
    if (!(at(SLOT_IS_STEREO_ENABLED)[0] == 0xB0 && at(SLOT_IS_STEREO_ENABLED)[1] == 0x01 && at(SLOT_IS_STEREO_ENABLED)[2] == 0xC3)
        && at(SLOT_IS_STEREO_ENABLED) != (uint8_t*)&Hk_IsStereoEnabled) {
        snprintf(err, errLen, "IsStereoEnabled slot unexpected"); return false;
    }
    // AdjustViewRect: shr dword [rbx],1 (SizeX /= 2) ; mov eax,[rcx+14h] (NumViews)
    if (!FindPattern("D1 2B 8B 41 14", at(SLOT_ADJUST_VIEW_RECT), at(SLOT_ADJUST_VIEW_RECT) + 0x20)) { snprintf(err, errLen, "AdjustViewRect slot unexpected"); return false; }
    if (!FindPattern("F3 0F 10 41 08", at(SLOT_PROJECTION), at(SLOT_PROJECTION) + 0x20)) { snprintf(err, errLen, "projection slot unexpected"); return false; }
    if (!FindPattern("0F 28 F3 8B FA", at(SLOT_CALC_OFFSET), at(SLOT_CALC_OFFSET) + 0x30)) { snprintf(err, errLen, "view offset slot unexpected"); return false; }

    Log("device: ctor +%llx vtable +%llx alloc +%llx controller +%llx UEngine+%x",
        (unsigned long long)(F.ctor - g_exe.base), (unsigned long long)((uint8_t*)F.vtable - g_exe.base),
        (unsigned long long)(F.allocator - g_exe.base), (unsigned long long)((uint8_t*)F.controllerVtable - g_exe.base), F.engineDeviceOffset);
    return true;
}

bool Hook(char* err, size_t errLen)
{
    if (g_hooked) return true;
    void** vt = F.vtable;
    origAdjust = (FnAdjust)vt[SLOT_ADJUST_VIEW_RECT];
    origOffset = (FnOffset)vt[SLOT_CALC_OFFSET];
    origProj = (FnProj)vt[SLOT_PROJECTION];
    origEnabled = (FnBool)vt[SLOT_IS_STEREO_ENABLED];
    bool ok = PatchPointer(&vt[SLOT_IS_STEREO_ENABLED], (void*)&Hk_IsStereoEnabled, nullptr)
        && PatchPointer(&vt[SLOT_ADJUST_VIEW_RECT], (void*)&Hk_AdjustViewRect, nullptr)
        && PatchPointer(&vt[SLOT_CALC_OFFSET], (void*)&Hk_CalculateStereoViewOffset, nullptr)
        && PatchPointer(&vt[SLOT_PROJECTION], (void*)&Hk_GetStereoProjectionMatrix, nullptr);
    if (!ok) { snprintf(err, errLen, "VirtualProtect failed (%lu)", GetLastError()); return false; }
    g_hooked = true;
    return true;
}

// Same as the engine's -emulatestereo path: new device, new reference controller, store both
// into GEngine->StereoRenderingDevice (a TSharedPtr: object, controller).
bool EnsureDevice(uint8_t* engine, char* err, size_t errLen)
{
    void** sp = (void**)(engine + F.engineDeviceOffset);
    if (sp[0]) {
        if (*(void***)sp[0] != F.vtable) { snprintf(err, errLen, "the engine already has a different stereo device (VR?)"); return false; }
        Log("stereo device already present");
        return true;
    }
    using FnNew = void* (*)(size_t);
    using FnCtor = void* (*)(void*, int32_t, int32_t, int32_t);
    void* dev = ((FnNew)F.allocator)(0x18);
    if (!dev) { snprintf(err, errLen, "allocation failed"); return false; }
    int32_t w = *F.resX, h = *F.resY;
    if (w <= 0 || h <= 0) { w = 1920; h = 1080; }
    ((FnCtor)F.ctor)(dev, w / 2, h, 2);
    auto* ctrl = (uint8_t*)((FnNew)F.allocator)(0x18);
    if (!ctrl) { snprintf(err, errLen, "allocation failed"); return false; }
    *(void**)ctrl = F.controllerVtable;
    *(int32_t*)(ctrl + 8) = 1;   // shared references
    *(int32_t*)(ctrl + 12) = 1;  // weak references (+1 while any shared exist)
    *(void**)(ctrl + 16) = dev;
    sp[1] = ctrl;
    sp[0] = dev;
    Log("created stereo device %p (fov %.1f, %dx%d, %d views)", dev, ((float*)dev)[2], ((int*)dev)[3], ((int*)dev)[4], ((int*)dev)[5]);
    return true;
}

} // namespace

// ---------------------------------------------------------------------------------------------
// Lua bridge

namespace {
struct LuaWrap { void* L; uint8_t pad[0xC0]; };
using LGetNumber = double (*)(const LuaWrap*, int);
using LSetNumber = void (*)(const LuaWrap*, double);
using LSetString = void (*)(const LuaWrap*, const char*, size_t);
using LGetStack = int (*)(const LuaWrap*);
LGetNumber lGetNumber; LSetNumber lSetNumber; LSetString lSetString; LGetStack lStackSize;

bool BindLua()
{
    if (lGetNumber) return true;
    HMODULE ue4ss = GetModuleHandleW(L"UE4SS.dll");
    if (!ue4ss) return false;
    lGetNumber = (LGetNumber)GetProcAddress(ue4ss, "?get_number@Lua@LuaMadeSimple@RC@@QEBANH@Z");
    lSetNumber = (LSetNumber)GetProcAddress(ue4ss, "?set_number@Lua@LuaMadeSimple@RC@@QEBAXN@Z");
    lSetString = (LSetString)GetProcAddress(ue4ss, "?set_string@Lua@LuaMadeSimple@RC@@QEBAXPEBD_K@Z");
    lStackSize = (LGetStack)GetProcAddress(ue4ss, "?get_stack_size@Lua@LuaMadeSimple@RC@@QEBAHXZ");
    return lGetNumber && lSetNumber && lSetString && lStackSize;
}

struct Args {
    LuaWrap w{};
    explicit Args(void* L) { w.L = L; }
    int count() const { return lStackSize(&w); }
    double num(double dflt = 0) { return count() > 0 ? lGetNumber(&w, 1) : dflt; }  // reads and removes the first argument
    void push(double v) { lSetNumber(&w, v); }
    void push(const char* s) { lSetString(&w, s, strlen(s)); }
};
} // namespace

// sbs3d_init(engineAddress) -> ok (1/0), message
extern "C" __declspec(dllexport) int sbs3d_init(void* L)
{
    if (!BindLua()) return 0;
    Args a(L);
    auto engine = (uint8_t*)(uintptr_t)a.num();
    char err[256] = "";
    static bool located = false;
    bool ok = InitModule();
    if (ok && !located) { ok = located = Locate(err, sizeof err); }
    if (ok) ok = Hook(err, sizeof err);
    if (ok && engine) ok = EnsureDevice(engine, err, sizeof err);
    if (ok) { char e2[256] = ""; if (!UI_Init(e2, sizeof e2)) Log("UI: %s (3D works, the UI stays as it is)", e2); }
    if (!ok) Log("init failed: %s", err);
    a.push(ok ? 1.0 : 0.0);
    a.push(ok ? (UI_Ready() ? "ok" : "ok (no UI copy)") : err);
    return 2;
}

// sbs3d_set(on, fov, convergence, separation, swapEyes, uiDepth)
extern "C" __declspec(dllexport) int sbs3d_set(void* L)
{
    if (!BindLua()) return 0;
    Args a(L);
    bool on = a.num() != 0;
    P.fov = a.num(90);
    P.convergence = a.num(300);
    P.separation = a.num(10);
    P.swap = a.num() != 0;
    double uiShift = a.num(0);
    if (on != g_on.load()) Log("3D %s (fov %.1f conv %.1f sep %.2f swap %d)", on ? "on" : "off", P.fov, P.convergence, P.separation, (int)P.swap);
    g_on = on && g_hooked;
    UI_Set(g_on, uiShift);
    return 0;
}

// sbs3d_status() -> device queries, eye frames, full view width, height, ui paints
extern "C" __declspec(dllexport) int sbs3d_status(void* L)
{
    if (!BindLua()) return 0;
    Args a(L);
    a.push((double)g_queries.load());
    a.push((double)g_eyeFrames.load());
    a.push((double)g_fullW.load());
    a.push((double)g_fullH.load());
    a.push((double)UI_Paints());
    return 5;
}

BOOL APIENTRY DllMain(HMODULE mod, DWORD reason, LPVOID)
{
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(mod);
        // Never unload: the engine's stereo device and the UI widget's vtable point into this DLL
        // once hooked, but Lua frees libraries it loaded when its state closes (UE4SS hot reload,
        // Ctrl+R). A reload then finds the DLL still loaded and hooked, and carries on.
        HMODULE pinned;
        GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_PIN,
                           (LPCWSTR)&DllMain, &pinned);
        InitializeCriticalSection(&g_logLock);
        GetModuleFileNameW(mod, g_logPath, MAX_PATH);
        wchar_t* dot = wcsrchr(g_logPath, L'.');
        if (dot) wcscpy(dot, L".log");
        FILE* f = _wfopen(g_logPath, L"w"); if (f) fclose(f);
        Log("sbs3d loaded");
    }
    return TRUE;
}
