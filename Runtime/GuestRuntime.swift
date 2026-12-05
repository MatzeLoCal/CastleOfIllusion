import Foundation

/// Global hooks the C runtime calls back into.
private nonisolated(unsafe) var activeRuntime: GuestRuntime?

/// Names a guest address for backtraces: "symbol +offset".
@_cdecl("coi_symbolize")
func coiSymbolize(_ address: UInt32, _ buffer: UnsafeMutablePointer<CChar>, _ size: UInt32) {
    let text = activeRuntime?.describe(address) ?? String(format: "0x%08X", address)
    _ = text.withCString { strlcpy(buffer, $0, Int(size)) }
}

/// The running game: the 4 GiB guest space with the original binary mapped into it, the guest heap,
/// the data imports, and the start-up sequence (static initializers, then WinMain).
final class GuestRuntime {
    let install: GameInstall
    let file: MachOFile
    let memory: GuestMemory
    let image: GuestImage
    let functions: FunctionTable
    /// Guest addresses of the data objects that stand in for imported data symbols.
    private(set) var dataImports: [String: UInt32] = [:]
    private var demangledCache: [UInt32: String] = [:]
    private let cacheLock = NSLock()

    init(install: GameInstall) throws {
        self.install = install
        file = try MachOFile(url: install.binaryURL)
        functions = try FunctionTable(file: file)
        memory = try GuestMemory()
        image = try GuestLoader.load(file, into: memory)
        try memory.setAccess(.readWrite, start: COI_ARENA_START, length: UInt64(COI_ARENA_END - COI_ARENA_START))
        coi_heap_init()
        coi_install_fault_handler()
        activeRuntime = self
        try installDataImports()
        // Reads come from the original bundle's Resources; writes (saves, prefs, logs) go to
        // ~/Library/Application Support/CastleOfIllusion. `COI_WRITABLE=<dir>` moves them elsewhere,
        // so test runs leave the player's saves alone.
        let resources = install.appURL.appending(path: "Contents/Resources").path
        let writable = ProcessInfo.processInfo.environment["COI_WRITABLE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "CastleOfIllusion")
        if ProcessInfo.processInfo.environment["COI_WRITABLE"] != nil { coi_log_text("Writable folder (COI_WRITABLE): \(writable.path)") }
        try FileManager.default.createDirectory(at: writable, withIntermediateDirectories: true)
        coi_set_paths(resources, writable.path)
        buildSteamInterfaces()
        buildDirect3DClasses()
        buildFeralGameObject()
    }

    // MARK: - Steam stand-in

    /// Builds one guest object per Steam interface. Each vtable copies the layout of Feral's IVapor
    /// class in the binary (so the slot order is exactly what the game was compiled against) and binds
    /// every slot by method name to a native handler, or to a logged stub.
    private func buildSteamInterfaces() {
        let classes = ["IVaporClient", "IVaporUser", "IVaporFriends", "IVaporUtils", "IVaporMatchmaking",
                       "IVaporMatchmakingServers", "IVaporUserStats", "IVaporApps", "IVaporNetworking", "IVaporRemoteStorage"]
        let starts = Set(functions.functions.map(\.address))
        var bound = 0, stubbed = 0
        for (kind, name) in classes.enumerated() {
            let symbol = "__ZTV\(name.count)\(name)"
            guard let vtable = file.symbols.first(where: { $0.name == symbol && $0.isDefinedInSection })?.value else {
                coi_log_text("Steam: \(symbol) not found")
                continue
            }
            var methods: [UInt32] = []
            while methods.count < 128 {
                let entry = memory.read32(vtable + 8 + UInt32(methods.count) * 4)
                guard starts.contains(entry) else { break }
                methods.append(entry)
            }
            let copy = coi_calloc(1, 8 + UInt32(methods.count) * 4)
            memory.write32(copy, memory.read32(vtable))
            memory.write32(copy + 4, memory.read32(vtable + 4))
            for (slot, method) in methods.enumerated() {
                let methodName = describe(method).components(separatedBy: " +").first ?? name
                let handler: coi_fn
                if let h = methodName.withCString({ coi_steam_handler($0) }) { handler = h; bound += 1 } else { handler = coi_steam_stub; stubbed += 1 }
                let thunk = methodName.withCString { coi_register_native(handler, $0, UInt32(kind)) }
                memory.write32(copy + 8 + UInt32(slot) * 4, thunk)
            }
            let object = coi_calloc(1, 64)
            memory.write32(object, copy + 8)
            coi_steam_set_interface(UInt32(kind), object)
        }
        coi_log_text("Steam stand-in: \(classes.count) interfaces, \(bound) methods implemented, \(stubbed) stubbed")
    }

    // MARK: - Diagnostics

    func describe(_ address: UInt32) -> String {
        guard let f = functions.function(containing: address) else {
            if address >= COI_IMPORT_THUNK_BASE, let i = image.importForThunk(address) { return "import \(i.symbolName)" }
            return String(format: "0x%08X", address)
        }
        cacheLock.lock()
        let name = demangledCache[f.address] ?? {
            let n = CxxDemangler.demangled(f.name)
            demangledCache[f.address] = n
            return n
        }()
        cacheLock.unlock()
        return "\(name) +\(address - f.address)"
    }

    func address(ofSymbol name: String) -> UInt32? {
        functions.functions.first { $0.names.contains(name) }?.address
    }

    // MARK: - Data imports

    /// Imported *data* symbols get real guest objects; their slots are re-pointed from the thunk
    /// address to the object. Imported functions keep their thunks (calls through them dispatch to
    /// the native implementations).
    private func installDataImports() throws {
        for entry in image.imports where Self.isData(entry.symbolName, calledThroughStub: entry.isLazy) {
            let object = try makeDataObject(entry.symbolName)
            dataImports[entry.symbolName] = object
            for slot in entry.slots {
                let old = memory.read32(slot)
                let addend = old &- entry.thunkAddress
                memory.write32(slot, object &+ addend)
            }
        }
        coi_set_data_imports(dataImports["___stdinp"] ?? 0, dataImports["___stdoutp"] ?? 0, dataImports["___stderrp"] ?? 0,
                             dataImports["__ZNSs4_Rep20_S_empty_rep_storageE"] ?? 0,
                             dataImports["__ZTVN10__cxxabiv117__class_type_infoE"] ?? 0,
                             dataImports["__ZTVN10__cxxabiv120__si_class_type_infoE"] ?? 0,
                             dataImports["__ZTVN10__cxxabiv121__vmi_class_type_infoE"] ?? 0)
        coi_set_cf_constant_class(dataImports["___CFConstantStringClassReference"] ?? 0)
    }

    /// Imported functions whose address is taken (bound non-lazily) and that stay callable thunks.
    static let functionPointers: Set<String> = ["___cxa_pure_virtual", "___gxx_personality_v0", "dyld_stub_binder", "__tlv_bootstrap"]

    /// An import is data when the binary never calls it through a stub; C++ names decide by mangling
    /// (typeinfo, vtables, VTTs and static data members are data, functions are not).
    static func isData(_ symbol: String, calledThroughStub: Bool) -> Bool {
        if symbol.hasPrefix("__Z") {
            if symbol.hasPrefix("__ZT") && !symbol.hasPrefix("__ZTv") && !symbol.hasPrefix("__ZTh") && !symbol.hasPrefix("__ZTc") { return true }
            return symbol.hasPrefix("__ZN") && symbol.hasSuffix("E")
        }
        return !calledThroughStub && !functionPointers.contains(symbol)
    }

    private func makeDataObject(_ symbol: String) throws -> UInt32 {
        func zeroed(_ bytes: UInt32) throws -> UInt32 {
            let p = coi_calloc(1, bytes)
            guard p != 0 else { throw GuestMemory.MemoryError(description: "out of guest memory for \(symbol)") }
            return p
        }
        switch symbol {
        case "___stack_chk_guard":
            let p = try zeroed(16)
            memory.write32(p, UInt32.random(in: 0x0100_0000 ... 0xFEFF_FFFF))
            return p
        case "___stdinp", "___stdoutp", "___stderrp":
            // The symbol is a FILE* variable; it points at a guest FILE the stdio layer recognises.
            let variable = try zeroed(16)
            let fileObject = try zeroed(96)
            memory.write32(variable, fileObject)
            return variable
        case "__DefaultRuneLocale":
            return try makeRuneLocale()
        case "__ZNSs4_Rep20_S_empty_rep_storageE":
            return try zeroed(64) // length 0, capacity 0, refcount 0, then the terminating NUL
        default:
            // typeinfo objects, vtables and constants: zeroed memory that native code can recognise
            // by address (vtables of the type_info kinds identify the typeinfo layout).
            return try zeroed(symbol.hasPrefix("__ZTV") ? 256 : 64)
        }
    }

    /// Darwin's ctype table in the i386 layout (pointers are 4 bytes there): runetype at 52,
    /// maplower at 1076, mapupper at 2100.
    private func makeRuneLocale() throws -> UInt32 {
        let p = coi_calloc(1, 4096)
        guard p != 0 else { throw GuestMemory.MemoryError(description: "out of guest memory for the rune locale") }
        let magic = Array("RuneMagA".utf8) + Array("NONE".utf8)
        for (k, b) in magic.enumerated() { memory.pointer(p + UInt32(k)).storeBytes(of: b, as: UInt8.self) }
        memory.write32(p + 48, 0xFFFD) // invalid rune
        withUnsafePointer(to: _DefaultRuneLocale) { locale in
            let raw = UnsafeRawPointer(locale)
            let runetype = raw.advanced(by: MemoryLayout<_RuneLocale>.offset(of: \_RuneLocale.__runetype)!)
            let maplower = raw.advanced(by: MemoryLayout<_RuneLocale>.offset(of: \_RuneLocale.__maplower)!)
            let mapupper = raw.advanced(by: MemoryLayout<_RuneLocale>.offset(of: \_RuneLocale.__mapupper)!)
            memory.pointer(p + 52).copyMemory(from: runetype, byteCount: 1024)
            memory.pointer(p + 1076).copyMemory(from: maplower, byteCount: 1024)
            memory.pointer(p + 2100).copyMemory(from: mapupper, byteCount: 1024)
        }
        return p
    }

    // MARK: - Start-up

    /// Runs the binary's C++ static initializers in order, as dyld would.
    func runStaticInitializers(_ cpu: UnsafeMutablePointer<coi_cpu>) {
        guard let section = file.section("__DATA", "__mod_init_func") else { return }
        let argv = guestArgv()
        let count = section.size / 4
        coi_log_text("running \(count) static initializers (lenient about missing imports)")
        coi_lenient_missing = 1
        for k in 0 ..< count {
            let function = memory.read32(section.address + k * 4)
            var args: [UInt32] = [1, argv, argv + 8, argv + 8, 0]
            _ = coi_invoke(cpu, function, 5, &args)
        }
        coi_lenient_missing = 0
        coi_log_text("static initializers done")
    }

    private func guestArgv() -> UInt32 {
        let path = coi_strdup_guest(install.binaryURL.path)
        let argv = coi_calloc(4, 4)
        memory.write32(argv, path)
        return argv
    }

    /// Calls the original game's WinMain(hInstance, hPrevInstance, lpCmdLine, nCmdShow).
    func runWinMain(_ cpu: UnsafeMutablePointer<coi_cpu>, commandLine: String = "") -> UInt32 {
        guard let winMain = functions.functions.first(where: { $0.name.hasPrefix("__Z7WinMainP") })?.address else {
            coi_log_text("WinMain not found")
            return 1
        }
        var args: [UInt32] = [0x0040_0000, 0, coi_strdup_guest(commandLine), 1]
        coi_log_text(String(format: "calling WinMain at 0x%08X", winMain))
        return coi_invoke(cpu, winMain, 4, &args)
    }

    /// Runs `body` on a host thread with a large stack (translated code uses the host stack for
    /// every guest call level) and a fresh guest CPU with its own guest stack.
    static func runOnGuestThread(name: String, guestStack: UInt32 = 16 << 20,
                                 _ body: @escaping (UnsafeMutablePointer<coi_cpu>) -> Void) -> Thread {
        let thread = Thread {
            guard let cpu = coi_new_cpu(guestStack) else { return }
            coi_set_current_cpu(cpu)
            body(cpu)
        }
        thread.name = name
        thread.stackSize = 256 << 20
        // Game threads do interactive work (the frame loop, input). Precise frame pacing comes
        // from coi_precise_sleep, not from the QoS.
        thread.qualityOfService = .userInteractive
        thread.start()
        return thread
    }
}
