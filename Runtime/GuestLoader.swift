import Foundation

/// One symbol the original binary imports from a system library.
struct GuestImport {
    let index: Int
    let symbolName: String
    let library: String
    /// The unique guest address standing in for this import (see COI_IMPORT_THUNK_BASE).
    let thunkAddress: UInt32
    /// Every guest pointer slot that the dynamic linker would have filled with this import.
    var slots: [UInt32] = []
    var isLazy = false
}

/// The original binary, mapped into guest memory.
struct GuestImage {
    struct MappedSegment {
        let segment: MachOSegment
        let access: GuestMemory.Access
    }

    let file: MachOFile
    let mappedSegments: [MappedSegment]
    let skippedSegments: [String]
    let imports: [GuestImport]
    /// Slot address → value written there (the thunk address plus the binding's addend).
    let patchedSlots: [UInt32: UInt32]
    let weakBindingCount: Int
    let entryPoint: UInt32?

    func importForThunk(_ address: UInt32) -> GuestImport? {
        guard address >= COI_IMPORT_THUNK_BASE else { return nil }
        let index = Int((address - COI_IMPORT_THUNK_BASE) / COI_IMPORT_THUNK_STRIDE)
        return index < imports.count ? imports[index] : nil
    }
}

/// Maps the original game binary into the guest address space at its own (fixed) addresses.
///
/// The binary is not position independent, so nothing is rebased. What dyld used to do for the
/// imports is replaced: each imported symbol gets a unique thunk address, and every slot dyld would
/// have bound is filled with that address. The guest code is never executed; the recompiled C reads
/// the same memory, and a call to a thunk address is routed to a native replacement.
enum GuestLoader {
    struct LoadError: Error, CustomStringConvertible {
        let description: String
    }

    static func load(_ file: MachOFile, into memory: GuestMemory) throws -> GuestImage {
        guard file.fileType == MachO.fileTypeExecute else {
            throw LoadError(description: "the game binary is not an executable (file type \(file.fileType))")
        }

        // 1. Decide what to map. __PAGEZERO stays inaccessible; __LINKEDIT is read from the file.
        var toMap: [MachOSegment] = []
        var skipped: [String] = []
        for segment in file.segments {
            if segment.vmSize == 0 || segment.initialProtection == 0 || segment.name == "__LINKEDIT" {
                skipped.append(segment.name)
                continue
            }
            guard segment.vmEnd <= UInt64(COI_IMPORT_THUNK_BASE) else {
                throw LoadError(description: "segment \(segment.name) reaches into the import thunk area")
            }
            toMap.append(segment)
        }

        // 2. Open the pages read-write and copy the file contents. Zero fill comes free: fresh pages are zero.
        for segment in toMap {
            try memory.setAccess(.readWrite, start: segment.vmAddress, length: UInt64(segment.vmSize))
            let copyLength = Int(min(segment.fileSize, segment.vmSize))
            guard copyLength > 0 else { continue }
            let start = Int(segment.fileOffset)
            try file.reader.check(start, copyLength, "segment \(segment.name)")
            memory.copy(file.reader.bytes[start ..< start + copyLength], to: segment.vmAddress)
        }

        // 3. Give every imported symbol a thunk address and fill the slots dyld would have bound.
        //    The numbering comes from the shared ImportList, so the recompiler's tables agree with it.
        let importList = ImportList(file: file)
        var imports = importList.entries.map {
            GuestImport(index: $0.index, symbolName: $0.symbolName, library: $0.library,
                        thunkAddress: COI_IMPORT_THUNK_BASE + UInt32($0.index) * COI_IMPORT_THUNK_STRIDE)
        }
        var patched: [UInt32: UInt32] = [:]
        var weakCount = 0
        for binding in file.bindings {
            if binding.kind == .weak {
                // Weak (coalesced) definitions resolve to the binary's own copies; nothing to patch.
                weakCount += 1
                continue
            }
            guard binding.bindType == 1 else {
                throw LoadError(description: "binding of \(binding.symbolName) uses unsupported bind type \(binding.bindType)")
            }
            guard toMap.contains(where: { $0.contains(binding.address) }) else {
                throw LoadError(description: String(format: "binding of %@ targets unmapped address 0x%08X",
                                                    binding.symbolName, binding.address))
            }
            guard let index = importList.index(library: binding.library, symbol: binding.symbolName) else {
                throw LoadError(description: "import \(binding.symbolName) is missing from the import list")
            }
            imports[index].slots.append(binding.address)
            if binding.kind == .lazy { imports[index].isLazy = true }
            let value = UInt32(truncatingIfNeeded: Int64(imports[index].thunkAddress) + binding.addend)
            memory.write32(binding.address, value)
            patched[binding.address] = value
        }
        let thunkLimit = UInt64(COI_IMPORT_THUNK_BASE) + UInt64(imports.count) * UInt64(COI_IMPORT_THUNK_STRIDE)
        guard thunkLimit <= COI_GUEST_SPACE_SIZE else {
            throw LoadError(description: "too many imports (\(imports.count)) for the thunk area")
        }

        // 4. Final protection per host page: writable if any writable segment touches the page.
        var pageAccess: [UInt64: GuestMemory.Access] = [:]
        let page = UInt64(memory.pageSize)
        for segment in toMap {
            let access: GuestMemory.Access = segment.isWritable ? .readWrite : .read
            for p in stride(from: memory.pageRange(start: segment.vmAddress, length: UInt64(segment.vmSize)).lowerBound,
                            to: memory.pageRange(start: segment.vmAddress, length: UInt64(segment.vmSize)).upperBound,
                            by: Int(page)) {
                if pageAccess[p] != .readWrite { pageAccess[p] = access }
            }
        }
        var mapped: [GuestImage.MappedSegment] = []
        for segment in toMap {
            mapped.append(.init(segment: segment, access: segment.isWritable ? .readWrite : .read))
        }
        // Apply in runs of equal access.
        let pages = pageAccess.keys.sorted()
        var runStart = 0
        while runStart < pages.count {
            var runEnd = runStart + 1
            while runEnd < pages.count, pages[runEnd] == pages[runEnd - 1] + page,
                  pageAccess[pages[runEnd]] == pageAccess[pages[runStart]] {
                runEnd += 1
            }
            try memory.setAccess(pageAccess[pages[runStart]]!, start: UInt32(pages[runStart]),
                                 length: UInt64(runEnd - runStart) * page)
            runStart = runEnd
        }

        return GuestImage(file: file, mappedSegments: mapped, skippedSegments: skipped, imports: imports,
                          patchedSlots: patched, weakBindingCount: weakCount, entryPoint: file.entryPoint)
    }
}
