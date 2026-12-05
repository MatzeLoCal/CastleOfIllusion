// coi_feral.c — the parts of Feral's application object (CMacGame) the game itself uses.
//
// The game asks Feral's launcher layer for its display options, full-screen state and delivery
// method. The port answers natively; the object's vtable copies CCastleOfIllusionGame's layout.

#include "include/coi_abi.h"

#define NATIVE(name) void n_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define RET(v) coi_return(cpu, (uint32_t)(v))

static uint32_t mac_game;
void coi_set_mac_game(uint32_t object) { mac_game = object; }

void coi_feral_stub(coi_cpu *cpu)
{
    coi_stub_note(coi_native_name());
    cpu->eax = 0;
    cpu->edx = 0;
    cpu->esp += 4;
}

NATIVE(__ZN8CMacGame10GetMacGameEv) { RET(mac_game); }
/// Asked once at start-up (oz::ViewerApp::Init): the saved choice decides the render window.
NATIVE(__ZNK8CMacGame13GetFullScreenEv) { RET(coi_display_get(NULL, NULL, NULL)); }
NATIVE(__ZN8CMacGame13SetGameWindowEPN7MacDoze6HWND__E) { coi_return_void(cpu); }
/// Feral's delivery methods: 0 DVD, 1 Download, 2 AppStore, 3 LegacyDVD, 4 Unknown, 5 AppStoreShim,
/// 6 Steam (names from Feral's support-report generator). The user's copy is the App Store edition.
NATIVE(__ZNK8CMacGame17GetDeliveryMethodEv) { RET(2); }

/// VideoOptions (from Feral's own LoadDisplayOptions): double gamma at 0, width 8, height 12,
/// bit depth 16, a word the launcher clears at 20, and antialiasing at 24 (the Video menu writes 4
/// when its AntiAlias box is ticked). The values are the port's saved ones (DisplayOptions.swift).
static void load_display_options(coi_cpu *cpu)
{
    uint32_t options = A(1);
    int32_t width = 1280, height = 720, antialias = 0;
    int full = coi_display_get(&width, &height, &antialias);
    coi_wf64(options, 1.0);
    coi_w32(options + 8, (uint32_t)width);
    coi_w32(options + 12, (uint32_t)height);
    coi_w32(options + 16, 32);
    coi_w32(options + 20, 0);
    coi_w32(options + 24, (uint32_t)antialias);
    coi_log("CMacGame::LoadDisplayOptions: %dx%d, %s, antialias %d", width, height, full ? "full screen" : "windowed", antialias);
    RET(1);
}
/// SaveDisplayOptions(VideoOptions const&, CString const&): the Video menu's CONFIRM (and its
/// revert on "No").
static void save_display_options(coi_cpu *cpu)
{
    uint32_t options = A(1);
    coi_display_save_mode((int32_t)coi_r32(options + 8), (int32_t)coi_r32(options + 12), (int32_t)coi_r32(options + 24));
    RET(1);
}
/// SetFullScreen(bool): the window enters or leaves macOS full screen.
static void set_full_screen(coi_cpu *cpu)
{
    coi_display_set_fullscreen((int32_t)(A(1) & 0xFF));
    coi_return_void(cpu);
}
static void returns_one(coi_cpu *cpu) { RET(1); }
static void returns_zero(coi_cpu *cpu) { RET(0); }
static void returns_void(coi_cpu *cpu) { coi_return_void(cpu); }

static const struct { const char *method; coi_fn fn; } handlers[] = {
    { "CMacGame::LoadDisplayOptions(", load_display_options },
    { "CMacGame::SaveDisplayOptions(", save_display_options },
    { "CMacGame::IsGameWindowActive(", returns_one },
    { "CMacGame::CanPause(", returns_one },
    { "CMacGame::IsPaused(", returns_zero },
    { "CMacGame::GetCanQuit(", returns_one },
    { "CMacGame::SetCanQuit(", returns_void },
    { "CMacGame::IsSandBoxed(", returns_one },
    { "CMacGame::IsValidSteamUser(", returns_one },
    { "CMacGame::SetGameMuted(", returns_void },
    { "CMacGame::SetFullScreen(", set_full_screen },
    { "CMacGame::SetGameGamma(", returns_void },
};

coi_fn coi_feral_handler(const char *method)
{
    for (size_t k = 0; k < sizeof handlers / sizeof handlers[0]; k++) {
        if (!strncmp(method, handlers[k].method, strlen(handlers[k].method))) return handlers[k].fn;
    }
    return NULL;
}

// Feral's CTimerTask (a member of CMacGame drives the launcher's housekeeping timer): not needed.
NATIVE(__ZN10CTimerTask12InstallTimerEdd) { coi_return_void(cpu); }
NATIVE(__ZN10CTimerTask11RemoveTimerEv) { coi_return_void(cpu); }
NATIVE(__ZNK10CTimerTask11IsInstalledEv) { RET(0); }
NATIVE(__ZNK10CTimerTask11IsRepeatingEv) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Feral's CFile, natively: the object holds {tag, guest pointer to a host path string}. Game code
// builds HFS colon paths from CMacFilePath::GetCurrentDir() (answered with the root "COIDATA"),
// e.g. "COIDATA:Overrides:<guid>:pc.tga", which maps onto Resources/Data/Overrides/<guid>/pc.tga.

#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

#define CFILE_TAG 0x46494F43u // "COIF"
static uint32_t cstring_ctor, cstring_utf8, ndata_set_data;

static uint32_t cstring_dtor;
void coi_set_cstring_destructor(uint32_t dtor) { cstring_dtor = dtor; }

void coi_set_feral_helpers(uint32_t ctor, uint32_t utf8, uint32_t set_data)
{
    cstring_ctor = ctor;
    cstring_utf8 = utf8;
    ndata_set_data = set_data;
}

/// Builds a CString at `result` (a guest address) from a host C string.
static void make_cstring(coi_cpu *cpu, uint32_t result, const char *text)
{
    uint32_t args[3] = { result, coi_strdup_guest(text), 0xFFFFFFFFu };
    coi_invoke(cpu, cstring_ctor, 3, args);
}

static const char *cstring_text(coi_cpu *cpu, uint32_t cstring)
{
    uint32_t args[1] = { cstring };
    return coi_str(coi_invoke(cpu, cstring_utf8, 1, args));
}

static const char *cfile_path(uint32_t file) { return coi_r32(file) == CFILE_TAG ? coi_str(coi_r32(file + 4)) : ""; }

static void cfile_set(uint32_t file, const char *host)
{
    if (coi_r32(file) == CFILE_TAG && coi_r32(file + 4)) coi_free(coi_r32(file + 4));
    coi_w32(file, CFILE_TAG);
    coi_w32(file + 4, coi_strdup_guest(host));
}

/// HFS colon paths (with the COIDATA root) or POSIX paths to a host path.
static void host_from_feral(const char *path, char *out, size_t size)
{
    if (!strncmp(path, "COIDATA", 7)) {
        char rel[1024];
        size_t n = 0;
        for (const char *s = path + 7; *s && n + 1 < sizeof rel; s++) {
            if (n == 0 && *s == ':') continue;
            rel[n++] = *s == ':' ? '/' : *s;
        }
        rel[n] = 0;
        char data[1100];
        snprintf(data, sizeof data, "Data/%s", rel);
        coi_host_path(data, out, size, 0);
        // coi_host_path resolves "Data/..." under Resources (it also searches Resources/Data/Data, harmlessly).
        return;
    }
    coi_host_path(path, out, size, 0);
}

/// These Feral accessors return `CString const&`: a reference to a string they keep. The port keeps a
/// small ring of guest CStrings for them; a slot's previous string is destroyed before reuse.
static uint32_t returned_string(coi_cpu *cpu, const char *text)
{
    static uint32_t ring[16];
    static uint32_t next;
    uint32_t k = __atomic_fetch_add(&next, 1, __ATOMIC_RELAXED) % 16;
    if (!ring[k]) ring[k] = coi_calloc(1, 64);
    else if (cstring_dtor) { uint32_t args[1] = { ring[k] }; coi_invoke(cpu, cstring_dtor, 1, args); }
    make_cstring(cpu, ring[k], text);
    return ring[k];
}

NATIVE(__ZN12CMacFilePath13GetCurrentDirEv)
{
    static uint32_t current;
    if (!current) { current = coi_calloc(1, 64); make_cstring(cpu, current, "COIDATA"); }
    RET(current);
}
NATIVE(__ZN5CFileC1Ev) { coi_w32(A(0), CFILE_TAG); coi_w32(A(0) + 4, coi_strdup_guest("")); coi_return_void(cpu); }
NATIVE(__ZN5CFileC1ERK7CStringl)
{
    char host[1200];
    host_from_feral(cstring_text(cpu, A(1)), host, sizeof host);
    coi_w32(A(0), 0);
    cfile_set(A(0), host);
    coi_return_void(cpu);
}
NATIVE(__ZN5CFileC1ERKS_) { coi_w32(A(0), 0); cfile_set(A(0), cfile_path(A(1))); coi_return_void(cpu); }
NATIVE(__ZN5CFileC2ERKS_) { coi_w32(A(0), 0); cfile_set(A(0), cfile_path(A(1))); coi_return_void(cpu); }
NATIVE(__ZN5CFileaSERKS_) { char copy[1200]; strlcpy(copy, cfile_path(A(1)), sizeof copy); cfile_set(A(0), copy); RET(A(0)); }
NATIVE(__ZN5CFileD1Ev)
{
    if (coi_r32(A(0)) == CFILE_TAG && coi_r32(A(0) + 4)) coi_free(coi_r32(A(0) + 4));
    coi_w32(A(0), 0);
    coi_return_void(cpu);
}
NATIVE(__ZN5CFileD0Ev)
{
    if (coi_r32(A(0)) == CFILE_TAG && coi_r32(A(0) + 4)) coi_free(coi_r32(A(0) + 4));
    coi_free(A(0));
    coi_return_void(cpu);
}
NATIVE(__ZNK5CFile6ExistsEv) { RET(access(cfile_path(A(0)), F_OK) == 0); }
NATIVE(__ZNK5CFileeqERKS_) { RET(strcmp(cfile_path(A(0)), cfile_path(A(1))) == 0); }
NATIVE(__ZNK5CFile11GetFullPathEl) { char copy[1200]; strlcpy(copy, cfile_path(A(0)), sizeof copy); RET(returned_string(cpu, copy)); }
NATIVE(__ZNK5CFile11GetFileNameEv)
{
    char copy[1200];
    strlcpy(copy, cfile_path(A(0)), sizeof copy);
    const char *slash = strrchr(copy, '/');
    RET(returned_string(cpu, slash ? slash + 1 : copy));
}
/// CFileUtilities::ReadData(CFile&, NData&): the whole file into the NData buffer.
NATIVE(__ZN14CFileUtilities8ReadDataER5CFileR5NData)
{
    const char *path = cfile_path(A(0));
    FILE *f = fopen(path, "rb");
    if (!f) { RET(0xFFFFFFD5u); return; } // fnfErr
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint32_t buffer = coi_malloc((uint32_t)size + 1);
    size_t n = fread(coi_ptr(buffer), 1, (size_t)size, f);
    fclose(f);
    uint32_t args[4] = { A(1), (uint32_t)n, buffer, 1 };
    coi_invoke(cpu, ndata_set_data, 4, args);
    coi_free(buffer);
    coi_log("Overrides: read %s (%zu bytes)", path, n);
    RET(0);
}
