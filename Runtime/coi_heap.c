// coi_heap.c — the guest heap inside the arena [COI_ARENA_START, COI_ARENA_END).
//
// Pages: a bitmap of 4 KiB guest pages, first fit from a moving hint. Freed pages are given back to
// the host (re-mapped as fresh zero pages where whole 16 KiB host pages are covered, zeroed
// otherwise), so the page allocator always hands out zeroed memory, as mmap does.
//
// malloc: a 16-byte header in front of every block keeps payloads 16-byte aligned (SSE code in the
// game relies on that, as Darwin's malloc guarantees it). Small sizes come from per-class free lists
// carved out of 64 KiB slabs; large sizes get their own pages.

#include "include/coi_abi.h"

#include <os/lock.h>
#include <sys/mman.h>
#include <unistd.h>

#define PAGE 4096u
#define PAGE_COUNT ((COI_ARENA_END - COI_ARENA_START) / PAGE)
#define WORDS ((PAGE_COUNT + 63) / 64)

static uint64_t page_bits[WORDS];
static uint32_t page_hint;
static os_unfair_lock page_lock = OS_UNFAIR_LOCK_INIT;

static int page_used(uint32_t p) { return (page_bits[p >> 6] >> (p & 63)) & 1; }
static void page_set(uint32_t p, int used)
{
    if (used) page_bits[p >> 6] |= 1ull << (p & 63);
    else page_bits[p >> 6] &= ~(1ull << (p & 63));
}

void coi_heap_init(void)
{
    memset(page_bits, 0, sizeof page_bits);
    page_hint = 0;
}

/// Finds `count` free pages whose first page address is a multiple of `align_pages`.
static uint32_t find_run(uint32_t count, uint32_t align_pages, uint32_t from, uint32_t to)
{
    uint32_t p = from;
    while (p + count <= to) {
        if (align_pages > 1) {
            uint32_t base = (COI_ARENA_START / PAGE + p);
            uint32_t rem = base % align_pages;
            if (rem) { p += align_pages - rem; continue; }
        }
        // skip fully used words quickly
        if ((p & 63) == 0 && page_bits[p >> 6] == ~0ull) { p += 64; continue; }
        uint32_t run = 0;
        while (run < count && !page_used(p + run)) run++;
        if (run == count) return p;
        p += run + 1;
    }
    return UINT32_MAX;
}

uint32_t coi_page_alloc(uint32_t bytes, uint32_t alignment)
{
    if (bytes == 0) bytes = 1;
    uint32_t count = (bytes + PAGE - 1) / PAGE;
    uint32_t align_pages = alignment > PAGE ? alignment / PAGE : 1;
    os_unfair_lock_lock(&page_lock);
    uint32_t p = find_run(count, align_pages, page_hint, PAGE_COUNT);
    if (p == UINT32_MAX) p = find_run(count, align_pages, 0, PAGE_COUNT);
    if (p == UINT32_MAX) {
        os_unfair_lock_unlock(&page_lock);
        return 0;
    }
    for (uint32_t k = 0; k < count; k++) page_set(p + k, 1);
    page_hint = p + count;
    os_unfair_lock_unlock(&page_lock);
    return COI_ARENA_START + p * PAGE;
}

void coi_page_free(uint32_t address, uint32_t bytes)
{
    if (address < COI_ARENA_START || address >= COI_ARENA_END || bytes == 0) return;
    uint32_t first = (address - COI_ARENA_START) / PAGE;
    uint32_t count = (bytes + PAGE - 1) / PAGE;
    if (first + count > PAGE_COUNT) count = PAGE_COUNT - first;

    // Hand the memory back zeroed: re-map whole host pages, clear the rest.
    uintptr_t start = (uintptr_t)(coi_guest_base + COI_ARENA_START + first * PAGE);
    uintptr_t end = start + (uintptr_t)count * PAGE;
    uintptr_t host_page = (uintptr_t)getpagesize();
    uintptr_t inner_start = (start + host_page - 1) & ~(host_page - 1);
    uintptr_t inner_end = end & ~(host_page - 1);
    if (inner_end > inner_start) {
        memset((void *)start, 0, inner_start - start);
        mmap((void *)inner_start, inner_end - inner_start, PROT_READ | PROT_WRITE,
             MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
        memset((void *)inner_end, 0, end - inner_end);
    } else {
        memset((void *)start, 0, end - start);
    }

    os_unfair_lock_lock(&page_lock);
    for (uint32_t k = 0; k < count; k++) page_set(first + k, 0);
    if (first < page_hint) page_hint = first;
    os_unfair_lock_unlock(&page_lock);
}

// ---------------------------------------------------------------------------------------------
// malloc

#define HEADER 16u
#define MAGIC 0xC0A11E57u
#define LARGE_CLASS 0xFFFFu
#define SLAB (64u * 1024u)

typedef struct header {
    uint32_t capacity;   // payload bytes available
    uint32_t magic;
    uint32_t klass;      // size class, or LARGE_CLASS
    uint32_t base;       // LARGE: first page of the allocation
} header;

static const uint32_t class_sizes[] = {
    16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 384, 448, 512,
    640, 768, 896, 1024, 1280, 1536, 1792, 2048, 2560, 3072, 3584, 4096,
    5120, 6144, 7168, 8192, 10240, 12288, 14336, 16384,
};
#define CLASS_COUNT (sizeof class_sizes / sizeof class_sizes[0])

static uint32_t free_lists[CLASS_COUNT];
static os_unfair_lock malloc_lock = OS_UNFAIR_LOCK_INIT;

static header *header_of(uint32_t payload) { return (header *)(coi_guest_base + payload - HEADER); }

static int class_for(uint32_t size)
{
    for (uint32_t k = 0; k < CLASS_COUNT; k++) if (size <= class_sizes[k]) return (int)k;
    return -1;
}

static uint32_t large_alloc(uint32_t size, uint32_t alignment)
{
    if (alignment < 16) alignment = 16;
    uint32_t total = size + HEADER + (alignment > 16 ? alignment : 0);
    uint32_t base = coi_page_alloc(total, PAGE);
    if (!base) return 0;
    uint32_t payload = (base + HEADER + alignment - 1) & ~(alignment - 1);
    header *h = header_of(payload);
    h->capacity = base + ((total + PAGE - 1) & ~(PAGE - 1)) - payload;
    h->magic = MAGIC;
    h->klass = LARGE_CLASS;
    h->base = base;
    return payload;
}

uint32_t coi_malloc(uint32_t size)
{
    int k = class_for(size ? size : 1);
    if (k < 0) return large_alloc(size, 16);
    os_unfair_lock_lock(&malloc_lock);
    if (!free_lists[k]) {
        uint32_t block = class_sizes[k] + HEADER;
        uint32_t slab_bytes = block * 16 > SLAB ? block * 16 : SLAB;
        uint32_t slab = coi_page_alloc(slab_bytes, PAGE);
        if (!slab) { os_unfair_lock_unlock(&malloc_lock); return 0; }
        // Thread the new blocks onto the free list (link word = first payload word).
        for (uint32_t offset = 0; offset + block <= slab_bytes; offset += block) {
            uint32_t payload = slab + offset + HEADER;
            header *h = header_of(payload);
            h->capacity = class_sizes[k];
            h->magic = MAGIC;
            h->klass = (uint32_t)k;
            h->base = 0;
            coi_w32(payload, free_lists[k]);
            free_lists[k] = payload;
        }
    }
    uint32_t payload = free_lists[k];
    free_lists[k] = coi_r32(payload);
    coi_w32(payload, 0);
    os_unfair_lock_unlock(&malloc_lock);
    return payload;
}

void coi_free(uint32_t payload)
{
    if (!payload) return;
    header *h = header_of(payload);
    if (h->magic != MAGIC) {
        coi_log("free of 0x%08X, which is not a guest heap block (ignored)", payload);
        return;
    }
    if (h->klass == LARGE_CLASS) {
        uint32_t base = h->base;
        uint32_t bytes = payload + h->capacity - base;
        h->magic = 0;
        coi_page_free(base, bytes);
        return;
    }
    os_unfair_lock_lock(&malloc_lock);
    coi_w32(payload, free_lists[h->klass]);
    free_lists[h->klass] = payload;
    os_unfair_lock_unlock(&malloc_lock);
}

uint32_t coi_calloc(uint32_t count, uint32_t size)
{
    uint64_t total = (uint64_t)count * size;
    if (total > 0xF0000000ull) return 0;
    uint32_t p = coi_malloc((uint32_t)total);
    if (p) memset(coi_guest_base + p, 0, (size_t)total);
    return p;
}

uint32_t coi_malloc_size(uint32_t payload)
{
    if (!payload) return 0;
    header *h = header_of(payload);
    return h->magic == MAGIC ? h->capacity : 0;
}

uint32_t coi_realloc(uint32_t payload, uint32_t size)
{
    if (!payload) return coi_malloc(size);
    if (size == 0) { coi_free(payload); return 0; }
    uint32_t capacity = coi_malloc_size(payload);
    if (size <= capacity) return payload;
    uint32_t fresh = coi_malloc(size);
    if (!fresh) return 0;
    memcpy(coi_guest_base + fresh, coi_guest_base + payload, capacity);
    coi_free(payload);
    return fresh;
}

uint32_t coi_memalign(uint32_t alignment, uint32_t size)
{
    if (alignment <= 16) return coi_malloc(size);
    return large_alloc(size, alignment);
}

uint32_t coi_strdup_guest(const char *host)
{
    size_t n = strlen(host) + 1;
    uint32_t p = coi_malloc((uint32_t)n);
    if (p) memcpy(coi_guest_base + p, host, n);
    return p;
}
