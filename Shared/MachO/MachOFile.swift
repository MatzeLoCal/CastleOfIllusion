import Foundation

/// Constants from <mach-o/loader.h>, <mach-o/nlist.h> and <mach-o/loader.h>'s dyld-info part,
/// for the 32-bit (i386) layout of the original game binary.
enum MachO {
    static let magic32: UInt32 = 0xFEED_FACE
    static let cpuTypeI386: UInt32 = 7
    static let fileTypeExecute: UInt32 = 2

    static let lcSegment: UInt32 = 0x1
    static let lcSymtab: UInt32 = 0x2
    static let lcUnixThread: UInt32 = 0x5
    static let lcDysymtab: UInt32 = 0xB
    static let lcLoadDylib: UInt32 = 0xC
    static let lcLoadWeakDylib: UInt32 = 0x8000_0018
    static let lcReexportDylib: UInt32 = 0x8000_001F
    static let lcLazyLoadDylib: UInt32 = 0x20
    static let lcLoadUpwardDylib: UInt32 = 0x8000_0023
    static let lcDyldInfo: UInt32 = 0x22
    static let lcDyldInfoOnly: UInt32 = 0x8000_0022
    static let lcMain: UInt32 = 0x8000_0028

    static let vmProtWrite: UInt32 = 2

    // Section types (flags & SECTION_TYPE)
    static let sNonLazySymbolPointers: UInt32 = 0x6
    static let sLazySymbolPointers: UInt32 = 0x7
    static let sSymbolStubs: UInt32 = 0x8

    static let indirectSymbolLocal: UInt32 = 0x8000_0000
    static let indirectSymbolAbs: UInt32 = 0x4000_0000
}

struct MachOSection {
    let segmentName: String
    let name: String
    let address: UInt32
    let size: UInt32
    let fileOffset: UInt32
    let alignment: UInt32
    let flags: UInt32
    /// For pointer and stub sections: the first index into the indirect symbol table.
    let reserved1: UInt32
    /// For stub sections: the size of one stub in bytes.
    let reserved2: UInt32

    var type: UInt32 { flags & 0xFF }
    var endAddress: UInt64 { UInt64(address) + UInt64(size) }
    func contains(_ a: UInt32) -> Bool { a >= address && UInt64(a) < endAddress }
}

struct MachOSegment {
    let index: Int
    let name: String
    let vmAddress: UInt32
    let vmSize: UInt32
    let fileOffset: UInt32
    let fileSize: UInt32
    let maxProtection: UInt32
    let initialProtection: UInt32
    let sections: [MachOSection]

    var vmEnd: UInt64 { UInt64(vmAddress) + UInt64(vmSize) }
    var isWritable: Bool { initialProtection & MachO.vmProtWrite != 0 }
    func contains(_ a: UInt32) -> Bool { a >= vmAddress && UInt64(a) < vmEnd }
}

struct MachOSymbol {
    let name: String
    let type: UInt8
    /// 1-based section number across all segments, 0 = none.
    let sectionNumber: UInt8
    let desc: UInt16
    let value: UInt32

    var isDebugEntry: Bool { type & 0xE0 != 0 }
    var isExternal: Bool { type & 0x01 != 0 }
    var isUndefined: Bool { !isDebugEntry && type & 0x0E == 0x0 }
    var isDefinedInSection: Bool { !isDebugEntry && type & 0x0E == 0xE }
}

/// One pointer the dynamic linker would have filled in for the original game.
struct MachOBinding {
    enum Kind: String { case nonLazy = "non-lazy", lazy, weak }

    let kind: Kind
    let address: UInt32
    let symbolName: String
    /// The library the symbol came from, or `<self>` / `<main>` / `<flat>` / `<weak>` for special ordinals.
    let library: String
    let libraryOrdinal: Int
    /// BIND_TYPE_POINTER = 1, TEXT_ABSOLUTE32 = 2, TEXT_PCREL32 = 3.
    let bindType: UInt8
    let addend: Int64
    let isWeakImport: Bool
}

/// The parsed original game binary: segments, symbols, libraries, entry point and dyld bindings.
///
/// It only reads; mapping the image into guest memory is the runtime's job.
final class MachOFile {
    let url: URL
    let reader: ByteReader
    let cpuType: UInt32
    let fileType: UInt32
    let flags: UInt32
    private(set) var segments: [MachOSegment] = []
    private(set) var symbols: [MachOSymbol] = []
    private(set) var libraries: [String] = []
    private(set) var indirectSymbols: [UInt32] = []
    private(set) var bindings: [MachOBinding] = []
    private(set) var entryPoint: UInt32?
    private(set) var entryPointSource = "none"
    private(set) var rebaseInfoSize: UInt32 = 0
    private(set) var exportInfoSize: UInt32 = 0

    var sections: [MachOSection] { segments.flatMap(\.sections) }

    convenience init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        try self.init(url: url, bytes: [UInt8](data))
    }

    init(url: URL, bytes: [UInt8]) throws {
        self.url = url
        reader = ByteReader(bytes)
        let magic = try reader.u32(0)
        guard magic == MachO.magic32 else {
            throw FormatError(String(format: "not a 32-bit Mach-O file (magic 0x%08X)", magic))
        }
        cpuType = try reader.u32(4)
        guard cpuType == MachO.cpuTypeI386 else {
            throw FormatError("not an i386 binary (cpu type \(cpuType))")
        }
        fileType = try reader.u32(12)
        let commandCount = Int(try reader.u32(16))
        let commandBytes = Int(try reader.u32(20))
        flags = try reader.u32(24)
        try reader.check(28, commandBytes, "load commands")
        try parseLoadCommands(count: commandCount, start: 28, end: 28 + commandBytes)
    }

    func section(_ segmentName: String, _ name: String) -> MachOSection? {
        sections.first { $0.segmentName == segmentName && $0.name == name }
    }

    func segment(named name: String) -> MachOSegment? {
        segments.first { $0.name == name }
    }

    func segment(containing address: UInt32) -> MachOSegment? {
        segments.first { $0.vmSize > 0 && $0.contains(address) }
    }

    /// The section a symbol's 1-based section number refers to.
    func section(number: UInt8) -> MachOSection? {
        let all = sections
        let index = Int(number) - 1
        return index >= 0 && index < all.count ? all[index] : nil
    }

    // MARK: - Load commands

    private var symtab: (symbolOffset: UInt32, symbolCount: UInt32, stringOffset: UInt32, stringSize: UInt32)?
    private var dyldInfo: [UInt32]?

    private func parseLoadCommands(count: Int, start: Int, end: Int) throws {
        var offset = start
        var segmentIndex = 0
        var indirect: (offset: UInt32, count: UInt32)?
        var textSegmentFileOffset: UInt32?
        var mainEntryOffset: UInt64?

        for commandNumber in 0 ..< count {
            let command = try reader.u32(offset)
            let size = Int(try reader.u32(offset + 4))
            guard size >= 8, offset + size <= end else {
                throw FormatError("load command \(commandNumber) has a bad size \(size)")
            }
            switch command {
            case MachO.lcSegment:
                let segment = try parseSegment(at: offset, index: segmentIndex)
                if segment.name == "__TEXT" { textSegmentFileOffset = segment.fileOffset }
                segments.append(segment)
                segmentIndex += 1
            case MachO.lcSymtab:
                symtab = (try reader.u32(offset + 8), try reader.u32(offset + 12),
                          try reader.u32(offset + 16), try reader.u32(offset + 20))
            case MachO.lcDysymtab:
                indirect = (try reader.u32(offset + 56), try reader.u32(offset + 60))
            case MachO.lcLoadDylib, MachO.lcLoadWeakDylib, MachO.lcReexportDylib,
                 MachO.lcLazyLoadDylib, MachO.lcLoadUpwardDylib:
                let nameOffset = Int(try reader.u32(offset + 8))
                libraries.append(try reader.cString(offset + nameOffset))
            case MachO.lcDyldInfo, MachO.lcDyldInfoOnly:
                dyldInfo = try (0 ..< 10).map { try reader.u32(offset + 8 + $0 * 4) }
            case MachO.lcMain:
                mainEntryOffset = try reader.u64(offset + 8)
            case MachO.lcUnixThread:
                // i386_THREAD_STATE: flavor, count, then eax ebx ecx edx edi esi ebp esp ss eflags eip ...
                entryPoint = try reader.u32(offset + 16 + 10 * 4)
                entryPointSource = "LC_UNIXTHREAD"
            default:
                break
            }
            offset += size
        }

        if let mainEntryOffset, let textSegmentFileOffset, let text = segment(named: "__TEXT") {
            entryPoint = text.vmAddress &+ UInt32(truncatingIfNeeded: mainEntryOffset) &- textSegmentFileOffset
            entryPointSource = "LC_MAIN"
        }
        try parseSymbols()
        if let indirect {
            try reader.check(Int(indirect.offset), Int(indirect.count) * 4, "indirect symbol table")
            indirectSymbols = try (0 ..< Int(indirect.count)).map { try reader.u32(Int(indirect.offset) + $0 * 4) }
        }
        if let dyldInfo {
            rebaseInfoSize = dyldInfo[1]
            exportInfoSize = dyldInfo[9]
            try parseBindings(offset: dyldInfo[2], size: dyldInfo[3], kind: .nonLazy)
            try parseBindings(offset: dyldInfo[6], size: dyldInfo[7], kind: .lazy)
            try parseBindings(offset: dyldInfo[4], size: dyldInfo[5], kind: .weak)
        }
    }

    private func parseSegment(at offset: Int, index: Int) throws -> MachOSegment {
        let name = try reader.fixedString(offset + 8, length: 16)
        let sectionCount = Int(try reader.u32(offset + 48))
        var sections: [MachOSection] = []
        for i in 0 ..< sectionCount {
            let s = offset + 56 + i * 68
            sections.append(MachOSection(
                segmentName: try reader.fixedString(s + 16, length: 16),
                name: try reader.fixedString(s, length: 16),
                address: try reader.u32(s + 32),
                size: try reader.u32(s + 36),
                fileOffset: try reader.u32(s + 40),
                alignment: try reader.u32(s + 44),
                flags: try reader.u32(s + 56),
                reserved1: try reader.u32(s + 60),
                reserved2: try reader.u32(s + 64)))
        }
        return MachOSegment(
            index: index, name: name,
            vmAddress: try reader.u32(offset + 24), vmSize: try reader.u32(offset + 28),
            fileOffset: try reader.u32(offset + 32), fileSize: try reader.u32(offset + 36),
            maxProtection: try reader.u32(offset + 40), initialProtection: try reader.u32(offset + 44),
            sections: sections)
    }

    private func parseSymbols() throws {
        guard let symtab else { return }
        let symbolOffset = Int(symtab.symbolOffset)
        let stringOffset = Int(symtab.stringOffset)
        try reader.check(symbolOffset, Int(symtab.symbolCount) * 12, "symbol table")
        try reader.check(stringOffset, Int(symtab.stringSize), "string table")
        symbols.reserveCapacity(Int(symtab.symbolCount))
        for i in 0 ..< Int(symtab.symbolCount) {
            let entry = symbolOffset + i * 12
            let stringIndex = Int(try reader.u32(entry))
            let name = stringIndex == 0 || stringIndex >= Int(symtab.stringSize)
                ? "" : try reader.cString(stringOffset + stringIndex)
            symbols.append(MachOSymbol(
                name: name, type: try reader.u8(entry + 4), sectionNumber: try reader.u8(entry + 5),
                desc: try reader.u16(entry + 6), value: try reader.u32(entry + 8)))
        }
    }

    // MARK: - dyld bind opcodes

    private func libraryName(ordinal: Int) -> String {
        switch ordinal {
        case 0: return "<self>"
        case -1: return "<main>"
        case -2: return "<flat>"
        case -3: return "<weak>"
        default: return ordinal >= 1 && ordinal <= libraries.count ? libraries[ordinal - 1] : "<ordinal \(ordinal)>"
        }
    }

    /// Decodes one dyld bind stream (bind, lazy bind or weak bind) for 4-byte pointers.
    private func parseBindings(offset: UInt32, size: UInt32, kind: MachOBinding.Kind) throws {
        guard size > 0 else { return }
        try reader.check(Int(offset), Int(size), "\(kind.rawValue) bind info")
        var cursor = ByteCursor(bytes: reader.bytes, start: Int(offset), end: Int(offset + size))
        var ordinal = 0
        var symbol = ""
        var symbolFlags: UInt8 = 0
        var bindType: UInt8 = 1
        var addend: Int64 = 0
        var segmentIndex = 0
        var segmentOffset: UInt64 = 0
        let pointerSize: UInt64 = 4

        func bind() throws {
            guard segmentIndex < segments.count else {
                throw FormatError("bind refers to segment \(segmentIndex), but there are \(segments.count)")
            }
            let segment = segments[segmentIndex]
            guard segmentOffset < UInt64(segment.vmSize) else {
                throw FormatError("bind of \(symbol) at \(segment.name)+0x\(String(segmentOffset, radix: 16)) is outside the segment")
            }
            bindings.append(MachOBinding(
                kind: kind, address: segment.vmAddress + UInt32(segmentOffset), symbolName: symbol,
                library: libraryName(ordinal: ordinal), libraryOrdinal: ordinal, bindType: bindType,
                addend: addend, isWeakImport: symbolFlags & 0x1 != 0))
        }

        loop: while !cursor.atEnd {
            let byte = try cursor.u8()
            let immediate = byte & 0x0F
            switch byte & 0xF0 {
            case 0x00: // DONE: ends each entry of the lazy stream, ends the others
                if kind != .lazy { break loop }
            case 0x10: ordinal = Int(immediate)
            case 0x20: ordinal = Int(try cursor.uleb128())
            case 0x30: ordinal = immediate == 0 ? 0 : Int(Int8(bitPattern: 0xF0 | immediate))
            case 0x40:
                symbolFlags = immediate
                symbol = try cursor.cString()
            case 0x50: bindType = immediate
            case 0x60: addend = try cursor.sleb128()
            case 0x70:
                segmentIndex = Int(immediate)
                segmentOffset = try cursor.uleb128()
            case 0x80: segmentOffset &+= try cursor.uleb128()
            case 0x90:
                try bind()
                segmentOffset &+= pointerSize
            case 0xA0:
                try bind()
                segmentOffset &+= pointerSize &+ (try cursor.uleb128())
            case 0xB0:
                try bind()
                segmentOffset &+= pointerSize &+ UInt64(immediate) * pointerSize
            case 0xC0:
                let times = try cursor.uleb128()
                let skip = try cursor.uleb128()
                for _ in 0 ..< times {
                    try bind()
                    segmentOffset &+= pointerSize &+ skip
                }
            default:
                throw FormatError(String(format: "unknown bind opcode 0x%02X in %@ bind info", byte, kind.rawValue))
            }
        }
    }

    // MARK: - Indirect symbols

    /// Symbol names for each slot of the pointer sections and each stub of the stub sections,
    /// taken from the indirect symbol table (the older, independent record of the same imports).
    func indirectSymbolSlots() -> [(address: UInt32, symbolName: String, sectionName: String)] {
        var result: [(UInt32, String, String)] = []
        for section in sections {
            let entrySize: UInt32
            switch section.type {
            case MachO.sNonLazySymbolPointers, MachO.sLazySymbolPointers: entrySize = 4
            case MachO.sSymbolStubs: entrySize = section.reserved2
            default: continue
            }
            guard entrySize > 0 else { continue }
            for i in 0 ..< section.size / entrySize {
                let tableIndex = Int(section.reserved1 + i)
                guard tableIndex < indirectSymbols.count else { break }
                let symbolIndex = indirectSymbols[tableIndex]
                if symbolIndex & (MachO.indirectSymbolLocal | MachO.indirectSymbolAbs) != 0 { continue }
                guard Int(symbolIndex) < symbols.count else { continue }
                result.append((section.address + i * entrySize, symbols[Int(symbolIndex)].name, section.name))
            }
        }
        return result
    }
}
