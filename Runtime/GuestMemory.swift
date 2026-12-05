import Darwin

/// The 4 GiB address space the 32-bit game lives in.
///
/// One reservation covers every 32-bit address, so guest pointers need no translation table: guest
/// address A is `base + A`. The reservation starts inaccessible; the loader opens exactly the pages
/// it maps, so a stray guest access outside them faults right away instead of reading garbage.
///
/// Host pages are 16 KiB on Apple Silicon and the game's segments are 4 KiB aligned, so protection
/// is per 16 KiB page. A page shared by two segments gets the more permissive access.
final class GuestMemory {
    enum Access: CustomStringConvertible {
        case none, read, readWrite

        var protection: Int32 {
            switch self {
            case .none: return PROT_NONE
            case .read: return PROT_READ
            case .readWrite: return PROT_READ | PROT_WRITE
            }
        }

        var description: String {
            switch self {
            case .none: return "---"
            case .read: return "r--"
            case .readWrite: return "rw-"
            }
        }
    }

    struct MemoryError: Error, CustomStringConvertible {
        let description: String
    }

    static let size = Int(COI_GUEST_SPACE_SIZE)

    let base: UnsafeMutableRawPointer
    let pageSize: Int

    init() throws {
        pageSize = Int(getpagesize())
        let mapping = mmap(nil, Self.size, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0)
        guard let mapping, mapping != UnsafeMutableRawPointer(bitPattern: -1) else {
            throw MemoryError(description: "could not reserve the 4 GiB guest address space: \(String(cString: strerror(errno)))")
        }
        base = mapping
        coi_guest_base = mapping.assumingMemoryBound(to: UInt8.self)
    }

    deinit {
        if coi_guest_base == base.assumingMemoryBound(to: UInt8.self) { coi_guest_base = nil }
        munmap(base, Self.size)
    }

    /// Host page range covering the guest bytes `[start, start + length)`.
    func pageRange(start: UInt32, length: UInt64) -> Range<UInt64> {
        let page = UInt64(pageSize)
        let first = UInt64(start) / page * page
        let end = min((UInt64(start) + length + page - 1) / page * page, UInt64(Self.size))
        return first ..< max(first, end)
    }

    /// Sets the access of every host page that touches `[start, start + length)`.
    func setAccess(_ access: Access, start: UInt32, length: UInt64) throws {
        let pages = pageRange(start: start, length: length)
        guard !pages.isEmpty else { return }
        if mprotect(base + Int(pages.lowerBound), Int(pages.count), access.protection) != 0 {
            throw MemoryError(description: String(
                format: "mprotect(%@) failed for guest 0x%08llX..0x%08llX: %@",
                access.description, pages.lowerBound, pages.upperBound, String(cString: strerror(errno))))
        }
    }

    func pointer(_ address: UInt32) -> UnsafeMutableRawPointer { base + Int(address) }

    func copy(_ bytes: ArraySlice<UInt8>, to address: UInt32) {
        bytes.withUnsafeBytes { source in
            guard let start = source.baseAddress else { return }
            pointer(address).copyMemory(from: start, byteCount: source.count)
        }
    }

    func read8(_ address: UInt32) -> UInt8 { coi_r8(address) }
    func read32(_ address: UInt32) -> UInt32 { coi_r32(address) }
    func write32(_ address: UInt32, _ value: UInt32) { coi_w32(address, value) }

    /// A NUL-terminated guest string, cut off after `maxLength` bytes.
    func string(at address: UInt32, maxLength: Int = 4096) -> String {
        var bytes: [UInt8] = []
        var a = address
        while bytes.count < maxLength {
            let b = read8(a)
            if b == 0 { break }
            bytes.append(b)
            a &+= 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
