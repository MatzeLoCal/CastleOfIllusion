// coi_imp_stdio.c — files and formatted I/O for the guest.
//
// Paths: the game uses Windows-style relative paths; they resolve against the original bundle's
// Resources (read-only) or, when a file is created or written, against the writable directory.
// A guest FILE* is the address of a small guest block; a table maps it to the host FILE*.
// printf-family arguments are read from the guest stack with i386 sizes (long = 4 bytes).

#include "include/coi_abi.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define S(n) coi_str(coi_arg(cpu, n))
#define P(n) coi_ptr(coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

// ---------------------------------------------------------------------------------------------
// Configuration

static char resources_dir[1024];
static char writable_dir[1024];

uint32_t coi_empty_string_rep;
uint32_t coi_class_type_info_vtable, coi_si_class_type_info_vtable, coi_vmi_class_type_info_vtable;

void coi_set_paths(const char *resources, const char *writable)
{
    strlcpy(resources_dir, resources, sizeof resources_dir);
    strlcpy(writable_dir, writable, sizeof writable_dir);
}

const char *coi_resources_dir(void) { return resources_dir; }

static int path_exists(const char *path)
{
    struct stat st;
    return stat(path, &st) == 0;
}

void coi_host_path(const char *guest, char *host, size_t size, int for_writing)
{
    char clean[1024];
    size_t n = 0;
    for (const char *s = guest; *s && n + 1 < sizeof clean; s++) clean[n++] = *s == '\\' ? '/' : *s;
    clean[n] = 0;
    const char *rel = clean;
    while (rel[0] == '.' && rel[1] == '/') rel += 2;
    if (clean[0] == '/') {
        // Absolute host paths pass through when they exist or point into our own directories.
        strlcpy(host, clean, size);
        return;
    }
    if (n >= 2 && clean[1] == ':') rel = clean + 2 + (clean[2] == '/');  // "C:/..." drive paths
    // The game's working directory was Resources/Data (Feral's directory mapping); its other files
    // sit directly in Resources. Writes and anything already written go to the writable directory.
    char in_writable[1200], in_data[1200], in_resources[1200];
    snprintf(in_writable, sizeof in_writable, "%s/%s", writable_dir, rel);
    snprintf(in_data, sizeof in_data, "%s/Data/%s", resources_dir, rel);
    snprintf(in_resources, sizeof in_resources, "%s/%s", resources_dir, rel);
    if (for_writing || path_exists(in_writable)) strlcpy(host, in_writable, size);
    else if (path_exists(in_data)) strlcpy(host, in_data, size);
    else strlcpy(host, in_resources, size);
}

static int writing_mode(const char *mode) { return strpbrk(mode, "wa+") != NULL; }

// ---------------------------------------------------------------------------------------------
// FILE objects

#define MAX_FILES 256
static struct { uint32_t guest; FILE *host; } files[MAX_FILES];
static os_unfair_lock files_lock = OS_UNFAIR_LOCK_INIT;

void coi_set_data_imports(uint32_t stdin_variable, uint32_t stdout_variable, uint32_t stderr_variable,
                          uint32_t empty_string_rep, uint32_t class_type_info_vtable,
                          uint32_t si_class_type_info_vtable, uint32_t vmi_class_type_info_vtable)
{
    if (stdin_variable) { files[0].guest = coi_r32(stdin_variable); files[0].host = stdin; }
    if (stdout_variable) { files[1].guest = coi_r32(stdout_variable); files[1].host = stdout; }
    if (stderr_variable) { files[2].guest = coi_r32(stderr_variable); files[2].host = stderr; }
    coi_empty_string_rep = empty_string_rep;
    coi_class_type_info_vtable = class_type_info_vtable;
    coi_si_class_type_info_vtable = si_class_type_info_vtable;
    coi_vmi_class_type_info_vtable = vmi_class_type_info_vtable;
}

static FILE *host_file(uint32_t guest)
{
    if (!guest) return NULL;
    os_unfair_lock_lock(&files_lock);
    FILE *f = NULL;
    for (int k = 0; k < MAX_FILES; k++) if (files[k].guest == guest) { f = files[k].host; break; }
    os_unfair_lock_unlock(&files_lock);
    return f;
}

static uint32_t register_file(FILE *f)
{
    uint32_t guest = coi_calloc(1, 96);
    os_unfair_lock_lock(&files_lock);
    for (int k = 3; k < MAX_FILES; k++) {
        if (!files[k].guest) { files[k].guest = guest; files[k].host = f; break; }
    }
    os_unfair_lock_unlock(&files_lock);
    return guest;
}

static void forget_file(uint32_t guest)
{
    os_unfair_lock_lock(&files_lock);
    for (int k = 3; k < MAX_FILES; k++) if (files[k].guest == guest) { files[k].guest = 0; files[k].host = NULL; }
    os_unfair_lock_unlock(&files_lock);
    coi_free(guest);
}

static void open_file(coi_cpu *cpu, const char *path, const char *mode)
{
    char host[1200];
    coi_host_path(path, host, sizeof host, writing_mode(mode));
    FILE *f = fopen(host, mode);
    if (!f) { coi_set_errno(errno); RET(0); return; }
    RET(register_file(f));
}

IMPORT(_fopen) { open_file(cpu, S(0), S(1)); }
IMPORT(_fopen_UNIX2003) { open_file(cpu, S(0), S(1)); }
IMPORT(_fclose)
{
    FILE *f = host_file(A(0));
    if (!f) { RET(-1); return; }
    int r = (f == stdin || f == stdout || f == stderr) ? 0 : fclose(f);
    if (A(0) != files[0].guest && A(0) != files[1].guest && A(0) != files[2].guest) forget_file(A(0));
    RET(r);
}
IMPORT(_fread)
{
    FILE *f = host_file(A(3));
    RET(f ? fread(P(0), A(1), A(2), f) : 0);
}
IMPORT(_fwrite)
{
    FILE *f = host_file(A(3));
    RET(f ? fwrite(P(0), A(1), A(2), f) : 0);
}
IMPORT(_fwrite_UNIX2003)
{
    FILE *f = host_file(A(3));
    RET(f ? fwrite(P(0), A(1), A(2), f) : 0);
}
IMPORT(_fseek)
{
    FILE *f = host_file(A(0));
    RET(f ? fseek(f, (int32_t)A(1), (int)A(2)) : -1);
}
IMPORT(_fseeko) { FILE *f = host_file(A(0)); RET(f ? fseeko(f, (off_t)(int64_t)coi_arg64(cpu, 1), (int)A(3)) : -1); }
IMPORT(_ftell) { FILE *f = host_file(A(0)); RET(f ? (uint32_t)ftell(f) : (uint32_t)-1); }
IMPORT(_ftello) { FILE *f = host_file(A(0)); coi_return64(cpu, f ? (uint64_t)ftello(f) : (uint64_t)-1); }
IMPORT(_rewind) { FILE *f = host_file(A(0)); if (f) rewind(f); coi_return_void(cpu); }
IMPORT(_fflush) { FILE *f = host_file(A(0)); RET(fflush(A(0) ? f : NULL)); }
IMPORT(_feof) { FILE *f = host_file(A(0)); RET(f ? feof(f) : 1); }
IMPORT(_ferror) { FILE *f = host_file(A(0)); RET(f ? ferror(f) : 1); }
IMPORT(_fileno) { FILE *f = host_file(A(0)); RET(f ? fileno(f) : -1); }
IMPORT(_getc) { FILE *f = host_file(A(0)); RET(f ? getc(f) : EOF); }
IMPORT(_fgetc) { FILE *f = host_file(A(0)); RET(f ? fgetc(f) : EOF); }
IMPORT(_ungetc) { FILE *f = host_file(A(1)); RET(f ? ungetc((int)A(0), f) : EOF); }
IMPORT(_fgets)
{
    FILE *f = host_file(A(2));
    char *r = f ? fgets(S(0), (int)A(1), f) : NULL;
    RET(r ? A(0) : 0);
}
IMPORT(_fputs) { FILE *f = host_file(A(1)); RET(f ? fputs(S(0), f) : EOF); }
IMPORT(_fputs_UNIX2003) { FILE *f = host_file(A(1)); RET(f ? fputs(S(0), f) : EOF); }
IMPORT(_fputc) { FILE *f = host_file(A(1)); RET(f ? fputc((int)A(0), f) : EOF); }
IMPORT(_putc) { FILE *f = host_file(A(1)); RET(f ? putc((int)A(0), f) : EOF); }
IMPORT(_puts) { RET(puts(S(0))); }
IMPORT(_putchar) { RET(putchar((int)A(0))); }

// ---------------------------------------------------------------------------------------------
// printf family

/// One conversion at a time: the spec is re-assembled for the host with host-sized types.
int coi_format(char *out, size_t size, const char *format, uint32_t args)
{
    size_t used = 0;
    char spec[64];
#define EMIT(...) do { \
        int w = snprintf(out + (used < size ? used : size), used < size ? size - used : 0, __VA_ARGS__); \
        if (w > 0) used += (size_t)w; \
    } while (0)
    for (const char *f = format; *f; f++) {
        if (*f != '%') {
            if (used + 1 < size) out[used] = *f;
            used++;
            continue;
        }
        const char *start = f++;
        if (*f == '%') { if (used + 1 < size) out[used] = '%'; used++; continue; }
        size_t n = 0;
        spec[n++] = '%';
        while (strchr("-+ #0'", *f) && n < 40) spec[n++] = *f++;
        if (*f == '*') { n += (size_t)snprintf(spec + n, sizeof spec - n, "%d", (int32_t)coi_r32(args)); args += 4; f++; }
        while (*f >= '0' && *f <= '9' && n < 40) spec[n++] = *f++;
        if (*f == '.') {
            spec[n++] = *f++;
            if (*f == '*') { n += (size_t)snprintf(spec + n, sizeof spec - n, "%d", (int32_t)coi_r32(args)); args += 4; f++; }
            while (*f >= '0' && *f <= '9' && n < 50) spec[n++] = *f++;
        }
        int longs = 0, half = 0, big = 0;
        for (;;) {
            if (*f == 'l') { longs++; f++; }
            else if (*f == 'h') { half++; f++; }
            else if (*f == 'q' || *f == 'j') { longs = 2; f++; }
            else if (*f == 'z' || *f == 't') { f++; }
            else if (*f == 'L') { big = 1; f++; }
            else break;
        }
        char c = *f;
        if (!c) break;
        switch (c) {
        case 'd': case 'i': case 'u': case 'o': case 'x': case 'X': case 'c':
            if (longs >= 2) {
                spec[n++] = 'l'; spec[n++] = 'l'; spec[n++] = c; spec[n] = 0;
                uint64_t v = coi_r64(args); args += 8;
                EMIT(spec, (unsigned long long)v);
            } else {
                if (half == 1 && c != 'c') spec[n++] = 'h';
                if (half >= 2 && c != 'c') { spec[n++] = 'h'; spec[n++] = 'h'; }
                spec[n++] = c; spec[n] = 0;
                uint32_t v = coi_r32(args); args += 4;
                EMIT(spec, v);
            }
            break;
        case 'f': case 'F': case 'e': case 'E': case 'g': case 'G': case 'a': case 'A': {
            double v;
            if (big) { v = coi_rf80(args); args += 16; } else { v = coi_rf64(args); args += 8; }
            spec[n++] = c; spec[n] = 0;
            EMIT(spec, v);
            break;
        }
        case 's': {
            uint32_t p = coi_r32(args); args += 4;
            if (longs) {
                // wide string: wchar_t is 4 bytes on both sides
                spec[n++] = 'l'; spec[n++] = 's'; spec[n] = 0;
                EMIT(spec, p ? (const wchar_t *)coi_ptr(p) : L"(null)");
            } else {
                spec[n++] = 's'; spec[n] = 0;
                EMIT(spec, p ? coi_str(p) : "(null)");
            }
            break;
        }
        case 'S': {
            uint32_t p = coi_r32(args); args += 4;
            spec[n++] = 'l'; spec[n++] = 's'; spec[n] = 0;
            EMIT(spec, p ? (const wchar_t *)coi_ptr(p) : L"(null)");
            break;
        }
        case 'p': {
            uint32_t v = coi_r32(args); args += 4;
            EMIT("0x%x", v);
            break;
        }
        case 'n': {
            uint32_t p = coi_r32(args); args += 4;
            if (p) coi_w32(p, (uint32_t)used);
            break;
        }
        default:
            // Unknown conversion: print it literally.
            for (const char *k = start; k <= f; k++) { if (used + 1 < size) out[used] = *k; used++; }
            break;
        }
    }
    if (size) out[used < size ? used : size - 1] = 0;
#undef EMIT
    return (int)used;
}

static void print_to(coi_cpu *cpu, FILE *f, const char *format, uint32_t args)
{
    char buffer[4096];
    int n = coi_format(buffer, sizeof buffer, format, args);
    if (n >= (int)sizeof buffer) {
        char *big = malloc((size_t)n + 1);
        coi_format(big, (size_t)n + 1, format, args);
        if (f) fputs(big, f);
        free(big);
    } else if (f) {
        fputs(buffer, f);
    }
    RET(n);
}

IMPORT(_printf) { print_to(cpu, stdout, S(0), cpu->esp + 8); }
IMPORT(_vprintf) { print_to(cpu, stdout, S(0), A(1)); }
IMPORT(_fprintf) { print_to(cpu, host_file(A(0)), S(1), cpu->esp + 12); }
IMPORT(_vfprintf) { print_to(cpu, host_file(A(0)), S(1), A(2)); }
IMPORT(_sprintf) { RET(coi_format(S(0), 1u << 20, S(1), cpu->esp + 12)); }
IMPORT(___sprintf_chk) { RET(coi_format(S(0), A(2) ? A(2) : 1u << 20, S(3), cpu->esp + 20)); }
IMPORT(_snprintf) { RET(coi_format(S(0), A(1), S(2), cpu->esp + 16)); }
IMPORT(___snprintf_chk) { RET(coi_format(S(0), A(1), S(4), cpu->esp + 24)); }
IMPORT(_vsnprintf) { RET(coi_format(S(0), A(1), S(2), A(3))); }
IMPORT(_vsprintf) { RET(coi_format(S(0), 1u << 20, S(1), A(2))); }
IMPORT(___vsnprintf_chk) { RET(coi_format(S(0), A(1), S(4), A(5))); }
IMPORT(_syslog) { char b[1024]; coi_format(b, sizeof b, S(1), cpu->esp + 12); coi_log("syslog: %s", b); coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// scanf family: each conversion is handed to the host sscanf separately, with i386 sizes mapped.

static int scan(const char *input, const char *format, uint32_t args)
{
    int assigned = 0;
    size_t position = 0;
    const char *f = format;
    while (*f) {
        // Copy literal text and one conversion into a chunk.
        char chunk[128];
        size_t n = 0;
        while (*f && *f != '%' && n < 100) chunk[n++] = *f++;
        if (!*f) {
            chunk[n] = 0;
            int consumed = -1;
            strlcat(chunk, "%n", sizeof chunk);
            sscanf(input + position, chunk, &consumed);
            break;
        }
        chunk[n++] = *f++;
        if (*f == '%') { chunk[n++] = *f++; chunk[n] = 0; int consumed = -1; strlcat(chunk, "%n", sizeof chunk); sscanf(input + position, chunk, &consumed); if (consumed < 0) break; position += (size_t)consumed; continue; }
        int suppress = 0;
        if (*f == '*') { suppress = 1; chunk[n++] = *f++; }
        while (*f >= '0' && *f <= '9' && n < 110) chunk[n++] = *f++;
        int longs = 0, half = 0;
        for (;;) {
            if (*f == 'l') { longs++; f++; }
            else if (*f == 'h') { half++; f++; }
            else if (*f == 'q' || *f == 'j') { longs = 2; f++; }
            else if (*f == 'z' || *f == 't' || *f == 'L') { f++; }
            else break;
        }
        char c = *f++;
        if (c == '[') {
            chunk[n++] = '[';
            if (*f == '^') chunk[n++] = *f++;
            if (*f == ']') chunk[n++] = *f++;
            while (*f && *f != ']' && n < 120) chunk[n++] = *f++;
            if (*f == ']') chunk[n++] = *f++;
        } else {
            if (strchr("dioux", c)) {
                if (longs >= 2) { chunk[n++] = 'l'; chunk[n++] = 'l'; }
                else if (half == 1) chunk[n++] = 'h';
                else if (half >= 2) { chunk[n++] = 'h'; chunk[n++] = 'h'; }
            } else if (strchr("feEgGaA", c) && longs) {
                chunk[n++] = 'l';
            }
            chunk[n++] = c;
        }
        chunk[n] = 0;
        strlcat(chunk, "%n", sizeof chunk);
        int consumed = -1;
        union { int64_t i; double d; float f; char s[4096]; } value;
        memset(&value, 0, 8);
        int got;
        if (suppress) got = sscanf(input + position, chunk, &consumed);
        else if (c == 's' || c == '[' || c == 'c') got = sscanf(input + position, chunk, value.s, &consumed);
        else got = sscanf(input + position, chunk, &value, &consumed);
        if (consumed < 0 || (!suppress && got < 1)) break;
        position += (size_t)consumed;
        if (suppress) continue;
        uint32_t dst = coi_r32(args);
        args += 4;
        assigned++;
        if (c == 's' || c == '[') strcpy(coi_str(dst), value.s);
        else if (c == 'c') coi_w8(dst, (uint8_t)value.s[0]);
        else if (strchr("feEgGaA", c)) { if (longs) coi_wf64(dst, value.d); else coi_wf32(dst, value.f); }
        else if (longs >= 2) coi_w64(dst, (uint64_t)value.i);
        else if (half == 1) coi_w16(dst, (uint16_t)value.i);
        else if (half >= 2) coi_w8(dst, (uint8_t)value.i);
        else coi_w32(dst, (uint32_t)value.i);
    }
    return assigned;
}

IMPORT(_sscanf) { RET(scan(S(0), S(1), cpu->esp + 12)); }
IMPORT(_vsscanf) { RET(scan(S(0), S(1), A(2))); }

// ---------------------------------------------------------------------------------------------
// POSIX files

static int open_flags(uint32_t flags) { return (int)flags; } // Darwin flag values on both sides

IMPORT(_open)
{
    char host[1200];
    uint32_t flags = A(1);
    coi_host_path(S(0), host, sizeof host, (flags & (O_WRONLY | O_RDWR | O_CREAT)) != 0);
    int fd = open(host, open_flags(flags), (int)A(2));
    if (fd < 0) coi_set_errno(errno);
    RET(fd);
}
IMPORT(_close) { RET(close((int)A(0))); }
IMPORT(_read) { RET(read((int)A(0), P(1), A(2))); }
IMPORT(_write) { RET(write((int)A(0), P(1), A(2))); }
IMPORT(_pread) { RET(pread((int)A(0), P(1), A(2), (off_t)(int64_t)coi_arg64(cpu, 3))); }
IMPORT(_pwrite) { RET(pwrite((int)A(0), P(1), A(2), (off_t)(int64_t)coi_arg64(cpu, 3))); }
IMPORT(_lseek) { coi_return64(cpu, (uint64_t)lseek((int)A(0), (off_t)(int64_t)coi_arg64(cpu, 1), (int)A(3))); }
IMPORT(_fsync) { RET(fsync((int)A(0))); }
IMPORT(_ftruncate) { RET(ftruncate((int)A(0), (off_t)(int64_t)coi_arg64(cpu, 1))); }
IMPORT(_fcntl) { RET(fcntl((int)A(0), (int)A(1), (int)A(2))); }

/// struct stat for i386 (non-INODE64): dev(4) ino(4) mode(2) nlink(2) uid(4) gid(4) rdev(4)
/// atime(8) mtime(8) ctime(8) size(8) blocks(8) blksize(4) flags(4) gen(4) lspare(4) qspare(16) = 96.
static void write_stat(uint32_t address, const struct stat *st)
{
    memset(coi_ptr(address), 0, 96);
    coi_w32(address + 0, (uint32_t)st->st_dev);
    coi_w32(address + 4, (uint32_t)st->st_ino);
    coi_w16(address + 8, st->st_mode);
    coi_w16(address + 10, st->st_nlink);
    coi_w32(address + 12, st->st_uid);
    coi_w32(address + 16, st->st_gid);
    coi_w32(address + 20, (uint32_t)st->st_rdev);
    coi_w32(address + 24, (uint32_t)st->st_atimespec.tv_sec);
    coi_w32(address + 28, (uint32_t)st->st_atimespec.tv_nsec);
    coi_w32(address + 32, (uint32_t)st->st_mtimespec.tv_sec);
    coi_w32(address + 36, (uint32_t)st->st_mtimespec.tv_nsec);
    coi_w32(address + 40, (uint32_t)st->st_ctimespec.tv_sec);
    coi_w32(address + 44, (uint32_t)st->st_ctimespec.tv_nsec);
    coi_w64(address + 48, (uint64_t)st->st_size);
    coi_w64(address + 56, (uint64_t)st->st_blocks);
    coi_w32(address + 64, (uint32_t)st->st_blksize);
}

/// struct stat64 (INODE64 layout) on i386: dev(4) mode(2) nlink(2) ino(8) uid gid rdev (4 each)
/// atime mtime ctime birthtime (8 each) size(8) blocks(8) blksize flags gen lspare(4 each) qspare(16) = 108.
static void write_stat64(uint32_t address, const struct stat *st)
{
    memset(coi_ptr(address), 0, 108);
    coi_w32(address + 0, (uint32_t)st->st_dev);
    coi_w16(address + 4, st->st_mode);
    coi_w16(address + 6, st->st_nlink);
    coi_w64(address + 8, st->st_ino);
    coi_w32(address + 16, st->st_uid);
    coi_w32(address + 20, st->st_gid);
    coi_w32(address + 24, (uint32_t)st->st_rdev);
    coi_w32(address + 28, (uint32_t)st->st_atimespec.tv_sec);
    coi_w32(address + 32, (uint32_t)st->st_atimespec.tv_nsec);
    coi_w32(address + 36, (uint32_t)st->st_mtimespec.tv_sec);
    coi_w32(address + 40, (uint32_t)st->st_mtimespec.tv_nsec);
    coi_w32(address + 44, (uint32_t)st->st_ctimespec.tv_sec);
    coi_w32(address + 48, (uint32_t)st->st_ctimespec.tv_nsec);
    coi_w32(address + 52, (uint32_t)st->st_birthtimespec.tv_sec);
    coi_w32(address + 56, (uint32_t)st->st_birthtimespec.tv_nsec);
    coi_w64(address + 60, (uint64_t)st->st_size);
    coi_w64(address + 68, (uint64_t)st->st_blocks);
    coi_w32(address + 76, (uint32_t)st->st_blksize);
}

static void do_stat(coi_cpu *cpu, int link, int wide)
{
    char host[1200];
    coi_host_path(S(0), host, sizeof host, 0);
    struct stat st;
    int r = link ? lstat(host, &st) : stat(host, &st);
    if (r == 0) { if (wide) write_stat64(A(1), &st); else write_stat(A(1), &st); }
    else coi_set_errno(errno);
    RET(r);
}
IMPORT(_stat) { do_stat(cpu, 0, 0); }
IMPORT(_lstat) { do_stat(cpu, 1, 0); }
IMPORT(_stat_INODE64) { do_stat(cpu, 0, 1); }
IMPORT(_stat64) { do_stat(cpu, 0, 1); }
IMPORT(_lstat_INODE64) { do_stat(cpu, 1, 1); }
IMPORT(_fstat)
{
    struct stat st;
    int r = fstat((int)A(0), &st);
    if (r == 0) write_stat(A(1), &st);
    RET(r);
}
IMPORT(_fstat64)
{
    struct stat st;
    int r = fstat((int)A(0), &st);
    if (r == 0) write_stat64(A(1), &st);
    RET(r);
}
IMPORT(_access)
{
    char host[1200];
    coi_host_path(S(0), host, sizeof host, 0);
    RET(access(host, (int)A(1)));
}
IMPORT(_mkdir)
{
    char host[1200];
    coi_host_path(S(0), host, sizeof host, 1);
    RET(mkdir(host, (mode_t)A(1)));
}
IMPORT(_unlink) { char host[1200]; coi_host_path(S(0), host, sizeof host, 1); RET(unlink(host)); }
IMPORT(_remove) { char host[1200]; coi_host_path(S(0), host, sizeof host, 1); RET(remove(host)); }
IMPORT(_rename)
{
    char from[1200], to[1200];
    coi_host_path(S(0), from, sizeof from, 1);
    coi_host_path(S(1), to, sizeof to, 1);
    RET(rename(from, to));
}
IMPORT(_chmod) { RET(0); }
IMPORT(_chown) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Feral's stdio wrappers (macdoze_*): same arguments as the C library calls.

void n__macdoze_fopen(coi_cpu *cpu) { coi_imp__fopen(cpu); }
void n__macdoze_fclose(coi_cpu *cpu) { coi_imp__fclose(cpu); }
void n__macdoze_fread(coi_cpu *cpu) { coi_imp__fread(cpu); }
void n__macdoze_fwrite(coi_cpu *cpu) { coi_imp__fwrite(cpu); }
void n__macdoze_fileno(coi_cpu *cpu) { coi_imp__fileno(cpu); }
void n__macdoze_snprintf(coi_cpu *cpu) { coi_imp__snprintf(cpu); }
void n__macdoze_vsnprintf(coi_cpu *cpu) { coi_imp__vsnprintf(cpu); }
void n__macdoze_wfopen(coi_cpu *cpu)
{
    // wchar_t is 4 bytes; paths and modes are ASCII in practice.
    char path[1024], mode[16];
    const int32_t *w = coi_ptr(A(0)), *m = coi_ptr(A(1));
    size_t k = 0;
    for (; w[k] && k + 1 < sizeof path; k++) path[k] = (char)w[k];
    path[k] = 0;
    for (k = 0; m[k] && k + 1 < sizeof mode; k++) mode[k] = (char)m[k];
    mode[k] = 0;
    open_file(cpu, path, mode);
}
IMPORT(_setlocale) { static uint32_t c; if (!c) c = coi_strdup_guest("C"); RET(c); }
