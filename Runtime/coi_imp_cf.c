// coi_imp_cf.c — CoreFoundation for the guest, bridged to the host's real CoreFoundation.
//
// A guest CFTypeRef is the address of a 16-byte guest handle {tag, table index, retain count, 0}
// that refers to a real host CF object, so every call runs on the host implementation (exact
// Unicode, comparison and case-mapping behaviour). Constant strings in the binary's __cfstring
// section ({isa, flags, cstr, length}) are recognised by their class pointer and bridged on first
// use. The guest's custom allocators are accepted and ignored.
//
// i386 sizes: CFIndex = long = 4 bytes, CFRange = two CFIndex passed by value, Boolean = 1 byte.

#include "include/coi_abi.h"

#include <CoreFoundation/CoreFoundation.h>
#include <os/lock.h>
#include <limits.h>
#include <stdlib.h>

#define IMPORT(name) void coi_imp_##name(coi_cpu *cpu)
#define A(n) coi_arg(cpu, n)
#define I(n) ((CFIndex)(int32_t)coi_arg(cpu, n))
#define RET(v) coi_return(cpu, (uint32_t)(v))

#define CF_TAG 0xCF0BEC75u

static CFTypeRef *objects;
static uint32_t object_capacity, object_count = 1;
static uint32_t free_list;
static os_unfair_lock cf_lock = OS_UNFAIR_LOCK_INIT;
static uint32_t constant_string_class;

void coi_set_cf_constant_class(uint32_t address) { constant_string_class = address; }

/// Wraps a host object (+1 retained by the caller's create/copy) into a new guest handle.
static uint32_t wrap(CFTypeRef host)
{
    if (!host) return 0;
    os_unfair_lock_lock(&cf_lock);
    uint32_t index;
    if (free_list) {
        index = free_list;
        free_list = (uint32_t)(uintptr_t)objects[index];
    } else {
        if (object_count >= object_capacity) {
            object_capacity = object_capacity ? object_capacity * 2 : 4096;
            objects = realloc(objects, object_capacity * sizeof *objects);
        }
        index = object_count++;
    }
    objects[index] = host;
    os_unfair_lock_unlock(&cf_lock);
    uint32_t handle = coi_calloc(1, 16);
    coi_w32(handle, CF_TAG);
    coi_w32(handle + 4, index);
    coi_w32(handle + 8, 1);
    return handle;
}

/// A new guest CFString (+1) for native code that must hand the game a string (device names).
uint32_t coi_cf_string(const char *utf8)
{
    return wrap(CFStringCreateWithCString(kCFAllocatorDefault, utf8, kCFStringEncodingUTF8));
}

/// The host object for a guest reference: a bridged handle, or a constant string from __cfstring.
static CFTypeRef host(uint32_t guest)
{
    if (!guest) return NULL;
    uint32_t tag = coi_r32(guest);
    if (tag == CF_TAG) return objects[coi_r32(guest + 4)];
    if (constant_string_class && tag == constant_string_class) {
        // Bridged once per constant and kept for the whole run (constants are never released).
        static struct { uint32_t address; CFStringRef string; } cache[2048];
        static os_unfair_lock cache_lock = OS_UNFAIR_LOCK_INIT;
        os_unfair_lock_lock(&cache_lock);
        for (int k = 0; k < 2048 && cache[k].address; k++) {
            if (cache[k].address == guest) { CFStringRef s = cache[k].string; os_unfair_lock_unlock(&cache_lock); return s; }
        }
        uint32_t flags = coi_r32(guest + 4);
        uint32_t bytes = coi_r32(guest + 8), length = coi_r32(guest + 12);
        CFStringRef s = (flags & 0x10)  // UTF-16 constant
            ? CFStringCreateWithCharacters(NULL, (const UniChar *)coi_ptr(bytes), (CFIndex)length)
            : CFStringCreateWithBytes(NULL, (const UInt8 *)coi_ptr(bytes), (CFIndex)length, kCFStringEncodingUTF8, false);
        for (int k = 0; k < 2048; k++) if (!cache[k].address) { cache[k].address = guest; cache[k].string = s; break; }
        os_unfair_lock_unlock(&cache_lock);
        return s;
    }
    coi_log("CF: 0x%08X is not a bridged CF object (tag 0x%08X)", guest, tag);
    return NULL;
}

#define H(n) host(A(n))
#define STR(n) ((CFStringRef)host(A(n)))
#define MSTR(n) ((CFMutableStringRef)host(A(n)))
#define RANGE(n) CFRangeMake(I(n), I((n) + 1))

static void release_guest(uint32_t guest)
{
    if (!guest || coi_r32(guest) != CF_TAG) return; // constants are never released
    uint32_t count = __atomic_sub_fetch((uint32_t *)coi_ptr(guest + 8), 1, __ATOMIC_ACQ_REL);
    if (count) return;
    uint32_t index = coi_r32(guest + 4);
    os_unfair_lock_lock(&cf_lock);
    CFTypeRef object = objects[index];
    objects[index] = (CFTypeRef)(uintptr_t)free_list;
    free_list = index;
    os_unfair_lock_unlock(&cf_lock);
    coi_w32(guest, 0);
    CFRelease(object);
    coi_free(guest);
}

// ---------------------------------------------------------------------------------------------
// Base

IMPORT(_CFRelease) { release_guest(A(0)); coi_return_void(cpu); }
IMPORT(_CFRetain)
{
    if (A(0) && coi_r32(A(0)) == CF_TAG) __atomic_add_fetch((uint32_t *)coi_ptr(A(0) + 8), 1, __ATOMIC_ACQ_REL);
    RET(A(0));
}
IMPORT(_CFGetRetainCount) { RET(A(0) && coi_r32(A(0)) == CF_TAG ? coi_r32(A(0) + 8) : 1); }
IMPORT(_CFHash) { RET((uint32_t)CFHash(H(0))); }
IMPORT(_CFEqual) { RET(CFEqual(H(0), H(1))); }
IMPORT(_CFGetTypeID) { RET((uint32_t)CFGetTypeID(H(0))); }
IMPORT(_CFStringGetTypeID) { RET((uint32_t)CFStringGetTypeID()); }
IMPORT(_CFDictionaryGetTypeID) { RET((uint32_t)CFDictionaryGetTypeID()); }
IMPORT(_CFArrayGetTypeID) { RET((uint32_t)CFArrayGetTypeID()); }
IMPORT(_CFNumberGetTypeID) { RET((uint32_t)CFNumberGetTypeID()); }
IMPORT(_CFBooleanGetTypeID) { RET((uint32_t)CFBooleanGetTypeID()); }
IMPORT(_CFDataGetTypeID) { RET((uint32_t)CFDataGetTypeID()); }
IMPORT(_CFAllocatorCreate) { RET(coi_calloc(1, 64)); }
IMPORT(_CFAllocatorGetDefault) { RET(0); }

// ---------------------------------------------------------------------------------------------
// Strings

IMPORT(_CFStringGetLength) { RET((uint32_t)CFStringGetLength(STR(0))); }
IMPORT(_CFStringCreateWithBytes)
{
    RET(wrap(CFStringCreateWithBytes(NULL, (const UInt8 *)coi_ptr(A(1)), I(2), (CFStringEncoding)A(3), (Boolean)(A(4) & 0xFF))));
}
IMPORT(_CFStringCreateWithCharacters) { RET(wrap(CFStringCreateWithCharacters(NULL, (const UniChar *)coi_ptr(A(1)), I(2)))); }
IMPORT(_CFStringCreateWithCString) { RET(wrap(CFStringCreateWithCString(NULL, coi_str(A(1)), (CFStringEncoding)A(2)))); }
IMPORT(_CFStringCreateCopy) { RET(wrap(CFStringCreateCopy(NULL, STR(1)))); }
IMPORT(_CFStringCreateMutable) { RET(wrap(CFStringCreateMutable(NULL, I(1)))); }
IMPORT(_CFStringCreateMutableCopy) { RET(wrap(CFStringCreateMutableCopy(NULL, I(1), STR(2)))); }
IMPORT(_CFStringCreateWithSubstring) { RET(wrap(CFStringCreateWithSubstring(NULL, STR(1), RANGE(2)))); }
IMPORT(_CFStringGetCharacterAtIndex) { RET(CFStringGetCharacterAtIndex(STR(0), I(1))); }
IMPORT(_CFStringGetCharacters) { CFStringGetCharacters(STR(0), RANGE(1), (UniChar *)coi_ptr(A(3))); coi_return_void(cpu); }
IMPORT(_CFStringGetBytes)
{
    CFIndex used = 0;
    CFIndex n = CFStringGetBytes(STR(0), RANGE(1), (CFStringEncoding)A(3), (UInt8)A(4), (Boolean)(A(5) & 0xFF),
                                 A(6) ? (UInt8 *)coi_ptr(A(6)) : NULL, I(7), &used);
    if (A(8)) coi_w32(A(8), (uint32_t)used);
    RET((uint32_t)n);
}
IMPORT(_CFStringGetCString) { RET(CFStringGetCString(STR(0), coi_str(A(1)), I(2), (CFStringEncoding)A(3))); }
IMPORT(_CFStringGetMaximumSizeForEncoding) { RET((uint32_t)CFStringGetMaximumSizeForEncoding(I(0), (CFStringEncoding)A(1))); }
IMPORT(_CFStringFindWithOptions)
{
    CFRange found;
    Boolean r = CFStringFindWithOptions(STR(0), STR(1), RANGE(2), (CFStringCompareFlags)A(4), &found);
    if (A(5)) { coi_w32(A(5), (uint32_t)found.location); coi_w32(A(5) + 4, (uint32_t)found.length); }
    RET(r);
}
IMPORT(_CFStringCompareWithOptions) { RET((uint32_t)(int32_t)CFStringCompareWithOptions(STR(0), STR(1), RANGE(2), (CFStringCompareFlags)A(4))); }
IMPORT(_CFStringCompare) { RET((uint32_t)(int32_t)CFStringCompare(STR(0), STR(1), (CFStringCompareFlags)A(2))); }
IMPORT(_CFStringHasPrefix) { RET(CFStringHasPrefix(STR(0), STR(1))); }
IMPORT(_CFStringHasSuffix) { RET(CFStringHasSuffix(STR(0), STR(1))); }
IMPORT(_CFStringGetIntValue) { RET((uint32_t)CFStringGetIntValue(STR(0))); }
IMPORT(_CFStringGetDoubleValue) { coi_return_double(cpu, CFStringGetDoubleValue(STR(0))); }
IMPORT(_CFStringAppend) { CFStringAppend(MSTR(0), STR(1)); coi_return_void(cpu); }
IMPORT(_CFStringAppendCString) { CFStringAppendCString(MSTR(0), coi_str(A(1)), (CFStringEncoding)A(2)); coi_return_void(cpu); }
IMPORT(_CFStringInsert) { CFStringInsert(MSTR(0), I(1), STR(2)); coi_return_void(cpu); }
IMPORT(_CFStringDelete) { CFStringDelete(MSTR(0), RANGE(1)); coi_return_void(cpu); }
IMPORT(_CFStringReplace) { CFStringReplace(MSTR(0), RANGE(1), STR(3)); coi_return_void(cpu); }
IMPORT(_CFStringReplaceAll) { CFStringReplaceAll(MSTR(0), STR(1)); coi_return_void(cpu); }
IMPORT(_CFStringFindAndReplace)
{
    RET((uint32_t)CFStringFindAndReplace(MSTR(0), STR(1), STR(2), RANGE(3), (CFStringCompareFlags)A(5)));
}
IMPORT(_CFStringUppercase) { CFStringUppercase(MSTR(0), NULL); coi_return_void(cpu); }
IMPORT(_CFStringLowercase) { CFStringLowercase(MSTR(0), NULL); coi_return_void(cpu); }
IMPORT(_CFStringTrimWhitespace) { CFStringTrimWhitespace(MSTR(0)); coi_return_void(cpu); }

// ---------------------------------------------------------------------------------------------
// Data and dictionaries (values are guest pointers or bridged objects; keys too)

IMPORT(_CFDataGetLength) { RET((uint32_t)CFDataGetLength((CFDataRef)H(0))); }
IMPORT(_CFDataGetBytes) { CFDataGetBytes((CFDataRef)H(0), RANGE(1), (UInt8 *)coi_ptr(A(3))); coi_return_void(cpu); }
IMPORT(_CFDataCreate) { RET(wrap(CFDataCreate(NULL, (const UInt8 *)coi_ptr(A(1)), I(2)))); }

// ---------------------------------------------------------------------------------------------
// URLs (FMOD's CD-audio codec checks every sound name against CD device paths)

IMPORT(_CFURLCreateWithFileSystemPath) { RET(wrap(CFURLCreateWithFileSystemPath(NULL, STR(1), (CFURLPathStyle)A(2), (Boolean)(A(3) & 0xFF)))); }
IMPORT(_CFURLCreateFromFileSystemRepresentation)
{
    RET(wrap(CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)coi_ptr(A(1)), I(2), (Boolean)(A(3) & 0xFF))));
}
IMPORT(_CFURLGetFileSystemRepresentation)
{
    RET(CFURLGetFileSystemRepresentation((CFURLRef)H(0), (Boolean)(A(1) & 0xFF), (UInt8 *)coi_ptr(A(2)), I(3)));
}
IMPORT(_CFURLCopyFileSystemPath) { RET(wrap(CFURLCopyFileSystemPath((CFURLRef)H(0), (CFURLPathStyle)A(1)))); }
IMPORT(_CFURLCopyLastPathComponent) { RET(wrap(CFURLCopyLastPathComponent((CFURLRef)H(0)))); }
IMPORT(_CFURLCopyPathExtension) { RET(wrap(CFURLCopyPathExtension((CFURLRef)H(0)))); }
IMPORT(_CFURLCreateCopyDeletingLastPathComponent) { RET(wrap(CFURLCreateCopyDeletingLastPathComponent(NULL, (CFURLRef)H(1)))); }
IMPORT(_CFURLCreateCopyAppendingPathComponent)
{
    RET(wrap(CFURLCreateCopyAppendingPathComponent(NULL, (CFURLRef)H(1), STR(2), (Boolean)(A(3) & 0xFF))));
}
IMPORT(_CFStringGetFileSystemRepresentation) { RET(CFStringGetFileSystemRepresentation(STR(0), (char *)coi_ptr(A(1)), I(2))); }

// ---------------------------------------------------------------------------------------------
// Bundles: the guest's main bundle is the user's original Castle of Illusion.app, so localized
// strings and Info.plist values come from Feral's own files through the host's lookup.

static uint32_t main_bundle;
static uint32_t guest_main_bundle(void)
{
    if (!main_bundle) {
        char path[1200];
        snprintf(path, sizeof path, "%s/../..", coi_resources_dir());
        char resolved[PATH_MAX];
        if (!realpath(path, resolved)) strlcpy(resolved, path, sizeof resolved);
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)resolved, (CFIndex)strlen(resolved), true);
        CFBundleRef bundle = CFBundleCreate(NULL, url);
        CFRelease(url);
        main_bundle = wrap(bundle);
        coi_log("CFBundle: main bundle is %s%s", resolved, bundle ? "" : " (FAILED)");
    }
    return main_bundle;
}

IMPORT(_CFBundleGetMainBundle) { RET(guest_main_bundle()); }
IMPORT(_CFBundleCopyLocalizedString)
{
    RET(wrap(CFBundleCopyLocalizedString((CFBundleRef)H(0), STR(1), STR(2), STR(3))));
}
IMPORT(_CFBundleGetIdentifier)
{
    // A "Get" result: the guest must not release it; keep one bridged copy.
    static uint32_t identifier;
    if (!identifier) {
        CFStringRef s = CFBundleGetIdentifier((CFBundleRef)H(0));
        if (s) identifier = wrap(CFRetain(s));
    }
    RET(identifier);
}
IMPORT(_CFBundleGetValueForInfoDictionaryKey)
{
    CFTypeRef value = CFBundleGetValueForInfoDictionaryKey((CFBundleRef)H(0), STR(1));
    RET(value ? wrap(CFRetain(value)) : 0); // leaks one handle per lookup; such lookups are rare
}
IMPORT(_CFBundleCopyResourceURL) { RET(wrap(CFBundleCopyResourceURL((CFBundleRef)H(0), STR(1), STR(2), STR(3)))); }
IMPORT(_CFBundleCopyResourcesDirectoryURL) { RET(wrap(CFBundleCopyResourcesDirectoryURL((CFBundleRef)H(0)))); }
IMPORT(_CFBundleCopyBundleURL) { RET(wrap(CFBundleCopyBundleURL((CFBundleRef)H(0)))); }

// No FSRefs exist in the port: FMOD's CD-audio probe then concludes the name is not a CD device.
IMPORT(_CFURLGetFSRef) { RET(0); }
