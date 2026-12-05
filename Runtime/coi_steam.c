// coi_steam.c — the Steam API the game expects, provided natively.
//
// On the Mac, Feral shipped a fake Steam (the IVapor* classes) that mapped the game's Steam calls to
// Game Center and local files. The port builds equivalent objects: GuestRuntime copies each IVapor
// vtable layout from the binary and binds every method by name to a handler here (or to a logged
// stub returning 0). Remote storage is backed by files in <writable>/RemoteStorage, so saves land
// there. Methods are cdecl with `this` as the first argument.

#include "include/coi_abi.h"

#include <dirent.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define NATIVE(name) void n_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

enum {
    STEAM_CLIENT, STEAM_USER, STEAM_FRIENDS, STEAM_UTILS, STEAM_MATCHMAKING, STEAM_MATCHMAKING_SERVERS,
    STEAM_USER_STATS, STEAM_APPS, STEAM_NETWORKING, STEAM_REMOTE_STORAGE, STEAM_COUNT
};
static uint32_t interfaces[STEAM_COUNT];

void coi_steam_set_interface(uint32_t kind, uint32_t object) { if (kind < STEAM_COUNT) interfaces[kind] = object; }

void coi_steam_stub(coi_cpu *cpu)
{
    coi_stub_note(coi_native_name());
    cpu->eax = 0;
    cpu->edx = 0;
    cpu->esp += 4;
}

static uint32_t guest_string(const char *text)
{
    // Strings handed to the game stay valid for the whole run.
    return coi_strdup_guest(text);
}

// ---------------------------------------------------------------------------------------------
// The flat API

NATIVE(_SteamAPI_Init) { coi_log("SteamAPI_Init: native Steam stand-in"); RET(1); }
NATIVE(_SteamAPI_IsSteamRunning) { RET(1); }
NATIVE(_SteamAPI_RestartAppIfNecessary) { RET(0); }
NATIVE(_SteamAPI_RunCallbacks) { coi_return_void(cpu); }
NATIVE(_SteamAPI_Shutdown) { coi_return_void(cpu); }
NATIVE(_SteamAPI_RegisterCallback) { coi_return_void(cpu); }
NATIVE(_SteamAPI_UnregisterCallback) { coi_return_void(cpu); }
NATIVE(_SteamAPI_RegisterCallResult) { coi_return_void(cpu); }
NATIVE(_SteamAPI_UnregisterCallResult) { coi_return_void(cpu); }
NATIVE(_SteamClient) { RET(interfaces[STEAM_CLIENT]); }
NATIVE(_SteamUser) { RET(interfaces[STEAM_USER]); }
NATIVE(_SteamFriends) { RET(interfaces[STEAM_FRIENDS]); }
NATIVE(_SteamUtils) { RET(interfaces[STEAM_UTILS]); }
NATIVE(_SteamMatchmaking) { RET(interfaces[STEAM_MATCHMAKING]); }
NATIVE(_SteamMatchmakingServers) { RET(interfaces[STEAM_MATCHMAKING_SERVERS]); }
NATIVE(_SteamUserStats) { RET(interfaces[STEAM_USER_STATS]); }
NATIVE(_SteamApps) { RET(interfaces[STEAM_APPS]); }
NATIVE(_SteamNetworking) { RET(interfaces[STEAM_NETWORKING]); }
NATIVE(_SteamRemoteStorage) { RET(interfaces[STEAM_REMOTE_STORAGE]); }

// ---------------------------------------------------------------------------------------------
// Remote storage (this, then arguments)

static void storage_path(const char *name, char *out, size_t size)
{
    char dir[1200];
    coi_host_path("RemoteStorage", dir, sizeof dir, 1);
    mkdir(dir, 0755);
    char clean[256];
    size_t n = 0;
    for (const char *s = name; *s && n + 1 < sizeof clean; s++) clean[n++] = (*s == '/' || *s == '\\') ? '_' : *s;
    clean[n] = 0;
    snprintf(out, size, "%s/%s", dir, clean);
}

static void rs_write(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    FILE *f = fopen(path, "wb");
    int ok = f && fwrite(coi_ptr(A(2)), 1, A(3), f) == A(3);
    if (f) fclose(f);
    coi_log("Steam remote storage: wrote %s (%u bytes)%s", S(1), A(3), ok ? "" : " FAILED");
    RET(ok);
}
static void rs_read(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    FILE *f = fopen(path, "rb");
    size_t n = f ? fread(coi_ptr(A(2)), 1, A(3), f) : 0;
    if (f) fclose(f);
    coi_log("Steam remote storage: read %s (%zu of %u bytes)", S(1), n, A(3));
    RET((uint32_t)n);
}
static void rs_exists(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    int exists = access(path, R_OK) == 0;
    coi_log("Steam remote storage: %s %s", S(1), exists ? "exists" : "does not exist");
    RET(exists);
}
static void rs_delete(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    RET(unlink(path) == 0);
}
static void rs_forget(coi_cpu *cpu) { RET(1); }
static void rs_size(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    struct stat st;
    RET(stat(path, &st) == 0 ? (uint32_t)st.st_size : 0);
}
static void rs_timestamp(coi_cpu *cpu)
{
    char path[1400];
    storage_path(S(1), path, sizeof path);
    struct stat st;
    coi_return64(cpu, stat(path, &st) == 0 ? (uint64_t)st.st_mtimespec.tv_sec : 0);
}
static int list_files(char names[][256], int max)
{
    char dir[1200];
    coi_host_path("RemoteStorage", dir, sizeof dir, 1);
    DIR *d = opendir(dir);
    int n = 0;
    if (!d) return 0;
    struct dirent *e;
    while ((e = readdir(d)) && n < max) {
        if (e->d_name[0] == '.') continue;
        strlcpy(names[n++], e->d_name, 256);
    }
    closedir(d);
    return n;
}
static void rs_count(coi_cpu *cpu)
{
    char names[64][256];
    RET(list_files(names, 64));
}
static void rs_name_and_size(coi_cpu *cpu)
{
    char names[64][256];
    int n = list_files(names, 64);
    int index = (int32_t)A(1);
    if (index < 0 || index >= n) { if (A(2)) coi_w32(A(2), 0); RET(guest_string("")); return; }
    char path[1400];
    storage_path(names[index], path, sizeof path);
    struct stat st;
    if (A(2)) coi_w32(A(2), stat(path, &st) == 0 ? (uint32_t)st.st_size : 0);
    RET(guest_string(names[index]));
}
static void rs_quota(coi_cpu *cpu)
{
    if (A(1)) coi_w32(A(1), 100u << 20);
    if (A(2)) coi_w32(A(2), 99u << 20);
    RET(1);
}

// ---------------------------------------------------------------------------------------------
// User stats and achievements (kept in memory for now)

static void stats_true(coi_cpu *cpu) { RET(1); }
static void stats_get_int(coi_cpu *cpu) { if (A(2)) coi_w32(A(2), 0); RET(1); }
static void stats_get_float(coi_cpu *cpu) { if (A(2)) coi_wf32(A(2), 0.0f); RET(1); }
static void stats_get_achievement(coi_cpu *cpu) { if (A(2)) coi_w8(A(2), 0); RET(1); }
static void stats_get_achievement_time(coi_cpu *cpu)
{
    if (A(2)) coi_w8(A(2), 0);
    if (A(3)) coi_w32(A(3), 0);
    RET(1);
}

// ---------------------------------------------------------------------------------------------
// User, friends, utils, apps, client

static void user_steam_id(coi_cpu *cpu) { coi_return64(cpu, 0x0110000100000001ull); }
static void user_data_folder(coi_cpu *cpu)
{
    char dir[1200];
    coi_host_path("RemoteStorage", dir, sizeof dir, 1);
    strlcpy(S(1), dir, A(2));
    RET(1);
}
static void friends_persona_name(coi_cpu *cpu)
{
    static uint32_t name;
    if (!name) name = guest_string("Player");
    RET(name);
}
static void friends_persona_state(coi_cpu *cpu) { RET(1); }
static void utils_app_id(coi_cpu *cpu) { RET(227600); }
static void utils_seconds(coi_cpu *cpu)
{
    static time_t start;
    if (!start) start = time(NULL);
    RET((uint32_t)(time(NULL) - start));
}
static void utils_universe(coi_cpu *cpu) { RET(1); }
static void utils_server_time(coi_cpu *cpu) { RET((uint32_t)time(NULL)); }
static void utils_country(coi_cpu *cpu)
{
    static uint32_t country;
    if (!country) country = guest_string("US");
    RET(country);
}
static void utils_battery(coi_cpu *cpu) { RET(255); }
static void apps_language(coi_cpu *cpu)
{
    static uint32_t language;
    if (!language) language = guest_string("english");
    RET(language);
}
static void apps_languages(coi_cpu *cpu)
{
    static uint32_t languages;
    if (!languages) languages = guest_string("english,french,german,italian,spanish,japanese");
    RET(languages);
}
static void client_interface(coi_cpu *cpu) { RET(interfaces[coi_native_user()]); }
static void client_user(coi_cpu *cpu) { RET(interfaces[STEAM_USER]); }
static void client_friends(coi_cpu *cpu) { RET(interfaces[STEAM_FRIENDS]); }
static void client_utils(coi_cpu *cpu) { RET(interfaces[STEAM_UTILS]); }
static void client_matchmaking(coi_cpu *cpu) { RET(interfaces[STEAM_MATCHMAKING]); }
static void client_servers(coi_cpu *cpu) { RET(interfaces[STEAM_MATCHMAKING_SERVERS]); }
static void client_stats(coi_cpu *cpu) { RET(interfaces[STEAM_USER_STATS]); }
static void client_apps(coi_cpu *cpu) { RET(interfaces[STEAM_APPS]); }
static void client_networking(coi_cpu *cpu) { RET(interfaces[STEAM_NETWORKING]); }
static void client_storage(coi_cpu *cpu) { RET(interfaces[STEAM_REMOTE_STORAGE]); }
static void returns_one(coi_cpu *cpu) { RET(1); }

static const struct { const char *method; coi_fn fn; } handlers[] = {
    { "IVaporRemoteStorage::FileWrite(", rs_write },
    { "IVaporRemoteStorage::FileRead(", rs_read },
    { "IVaporRemoteStorage::FileExists(", rs_exists },
    { "IVaporRemoteStorage::FilePersisted(", rs_exists },
    { "IVaporRemoteStorage::FileDelete(", rs_delete },
    { "IVaporRemoteStorage::FileForget(", rs_forget },
    { "IVaporRemoteStorage::GetFileSize(", rs_size },
    { "IVaporRemoteStorage::GetFileTimestamp(", rs_timestamp },
    { "IVaporRemoteStorage::GetFileCount(", rs_count },
    { "IVaporRemoteStorage::GetFileNameAndSize(", rs_name_and_size },
    { "IVaporRemoteStorage::GetQuota(", rs_quota },
    { "IVaporUserStats::RequestCurrentStats(", stats_true },
    { "IVaporUserStats::GetStat(char const*, int*)", stats_get_int },
    { "IVaporUserStats::GetStat(char const*, float*)", stats_get_float },
    { "IVaporUserStats::SetStat(", stats_true },
    { "IVaporUserStats::GetAchievement(", stats_get_achievement },
    { "IVaporUserStats::GetAchievementAndUnlockTime(", stats_get_achievement_time },
    { "IVaporUserStats::SetAchievement(", stats_true },
    { "IVaporUserStats::ClearAchievement(", stats_true },
    { "IVaporUserStats::StoreStats(", stats_true },
    { "IVaporUserStats::IndicateAchievementProgress(", stats_true },
    { "IVaporUser::GetHSteamUser(", returns_one },
    { "IVaporUser::BLoggedOn(", returns_one },
    { "IVaporUser::GetSteamID(", user_steam_id },
    { "IVaporUser::GetUserDataFolder(", user_data_folder },
    { "IVaporFriends::GetPersonaName(", friends_persona_name },
    { "IVaporFriends::GetPersonaState(", friends_persona_state },
    { "IVaporUtils::GetAppID(", utils_app_id },
    { "IVaporUtils::GetSecondsSinceAppActive(", utils_seconds },
    { "IVaporUtils::GetSecondsSinceComputerActive(", utils_seconds },
    { "IVaporUtils::GetConnectedUniverse(", utils_universe },
    { "IVaporUtils::GetServerRealTime(", utils_server_time },
    { "IVaporUtils::GetIPCountry(", utils_country },
    { "IVaporUtils::GetCurrentBatteryPower(", utils_battery },
    { "IVaporApps::BIsSubscribed(", returns_one },
    { "IVaporApps::BIsSubscribedApp(", returns_one },
    { "IVaporApps::GetCurrentGameLanguage(", apps_language },
    { "IVaporApps::GetAvailableGameLanguages(", apps_languages },
    { "IVaporClient::CreateSteamPipe(", returns_one },
    { "IVaporClient::ConnectToGlobalUser(", returns_one },
    { "IVaporClient::GetISteamUser(", client_user },
    { "IVaporClient::GetISteamFriends(", client_friends },
    { "IVaporClient::GetISteamUtils(", client_utils },
    { "IVaporClient::GetISteamMatchmaking(", client_matchmaking },
    { "IVaporClient::GetISteamMatchmakingServers(", client_servers },
    { "IVaporClient::GetISteamUserStats(", client_stats },
    { "IVaporClient::GetISteamApps(", client_apps },
    { "IVaporClient::GetISteamNetworking(", client_networking },
    { "IVaporClient::GetISteamRemoteStorage(", client_storage },
};

/// The handler for a demangled method name, or NULL (the caller binds the logged stub).
coi_fn coi_steam_handler(const char *method)
{
    (void)client_interface;
    for (size_t k = 0; k < sizeof handlers / sizeof handlers[0]; k++) {
        if (!strncmp(method, handlers[k].method, strlen(handlers[k].method))) return handlers[k].fn;
    }
    return NULL;
}
