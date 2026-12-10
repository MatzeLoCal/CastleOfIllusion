import Foundation

/// Which functions of the original binary are translated to C and which are replaced natively.
///
/// Replaced: Feral's IndirectX (Direct3D 9 / DirectInput on OpenGL), CryptoPP, Lua, the crash
/// reporter and all Objective-C methods. Everything else (the oz engine and game, Bullet, tinyxml2,
/// FMOD, tcmalloc, the STL instances, Feral's C++ utilities) is translated. Translated code that
/// calls a replaced function goes through `n_XXXXXXXX`, which the native layer implements.
enum TranslationSet {
    static let nativeDemangledPrefixes = [
        "IndirectX::", "non-virtual thunk to IndirectX::", "virtual thunk to IndirectX::",
        "CryptoPP::", "non-virtual thunk to CryptoPP::", "virtual thunk to CryptoPP::",
        "feral_lua::",
        // Feral's Cocoa application class and the game's subclass of it: the port starts the game at
        // WinMain instead, so nothing of these runs; the few accessors game code calls are native.
        "CMacGame::", "CCastleOfIllusionGame::",
    ]
    static let nativeSymbolPrefixes = ["-[", "+[", "_lua", "_plcrash", "_PLCrash"]

    /// Feral's Win32 emulation and platform glue that the game calls: replaced at the Win32 level,
    /// so none of Feral's Cocoa / CoreFoundation layer has to run.
    static let platformSymbolPrefixes = ["_macdoze_", "_Steam", "__ZN7MacDoze", "__ZN18CGamePadController", "__ZN17CProcessUtilities",
                                         "__ZN10CTimerTask", "__ZNK10CTimerTask",
                                         // Feral's file object: native, holding a host path (game code uses it
                                         // for the Overrides lookup in oz::PakFile::LoadFile)
                                         "__ZN5CFile", "__ZNK5CFile", "__ZN14CFileUtilities8ReadDataER5CFileR5NData",
                                         "__ZN12CMacFilePath13GetCurrentDirEv"]

    /// Win32-style C functions (`_CreateEventA`, `_QueryPerformanceCounter` …): a capital letter after
    /// the leading underscore and no further underscores. expat (`_Xml…`) stays translated.
    static func isWin32Function(_ symbol: String) -> Bool {
        let body = symbol.dropFirst()
        guard symbol.hasPrefix("_"), let first = body.first, first.isUppercase, !symbol.hasPrefix("_Xml") else { return false }
        return body.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    /// Game functions the port wraps, by symbol → the native hook's C name. The function is still
    /// translated, but every call (direct, tail, indirect, `coi_invoke`) goes to the hook, which
    /// runs the translated original through `<hook>_original` (generated) when it wants to.
    static let hooks: [String: String] = [
        // Key-press hints time out (Runtime/Game/PromptTimeOut.swift).
        "__ZN2oz31UIMessageTriggerRouterComponent18SendTriggerMessageEPNS_6EntityEPNS0_18TriggerMessageTypeE":
            "coi_hook_SendTriggerMessage",
        // First-person camera (Runtime/Game/FirstPerson.swift).
        "__ZN2oz6Camera3SetENS_7Vector3ES1_S1_f": "coi_hook_CameraSet",
        "__ZN2oz15PlayerComponent6UpdateEf": "coi_hook_PlayerUpdate",
        "__ZN2oz20SkinnedMeshComponent4DrawEi": "coi_hook_SkinnedMeshDraw",
    ]

    /// The reason a function is replaced natively, or nil when it is translated.
    static func nativeReason(symbol: String, demangled: String) -> String? {
        if isWin32Function(symbol) { return "Win32" }
        if !symbol.hasPrefix("__ZN7MacDoze8IUnknown"), let p = platformSymbolPrefixes.first(where: { symbol.hasPrefix($0) }) { return p }
        if let p = nativeSymbolPrefixes.first(where: { symbol.hasPrefix($0) }) { return p }
        if let p = nativeDemangledPrefixes.first(where: { demangled.hasPrefix($0) }) { return p }
        return nil
    }
}

/// Everything the generator knows about the binary.
final class Program {
    enum Kind { case translated, native }

    let file: MachOFile
    let functions: FunctionTable
    let memory: GuestBytes
    let imports: ImportList
    /// Stub address in __symbol_stub → import index.
    private(set) var stubImport: [UInt32: Int] = [:]
    private(set) var kind: [UInt32: Kind] = [:]
    private(set) var demangled: [UInt32: String] = [:]
    private(set) var decoded: [UInt32: DecodedFunction] = [:]
    /// C identifier for each import.
    private(set) var importSymbol: [String] = []
    /// C identifier for each natively replaced function: `n_` plus its sanitized symbol name.
    private(set) var nativeSymbol: [UInt32: String] = [:]
    /// The hook of each wrapped translated function (`TranslationSet.hooks`).
    private(set) var hookName: [UInt32: String] = [:]

    init(file: MachOFile) throws {
        self.file = file
        functions = try FunctionTable(file: file)
        memory = GuestBytes(file: file)
        imports = ImportList(file: file)

        // Stubs → imports, through the indirect symbol table (each stub's symbol name and library).
        var byName: [String: Int] = [:]
        for entry in imports.entries where byName[entry.symbolName] == nil { byName[entry.symbolName] = entry.index }
        for slot in file.indirectSymbolSlots() where slot.sectionName.contains("stub") {
            if let index = byName[slot.symbolName] { stubImport[slot.address] = index }
        }

        // Unique C names for the imports.
        var used: Set<String> = []
        for entry in imports.entries {
            var name = "coi_imp_" + Self.sanitize(entry.symbolName)
            if used.contains(name) { name += "_\(entry.index)" }
            used.insert(name)
            importSymbol.append(name)
        }

        let decoder = FunctionDecoder(decoder: X86Decoder(memory: memory), memory: memory)
        var nativeNames: Set<String> = []
        for f in functions.functions {
            let name = CxxDemangler.demangled(f.name)
            demangled[f.address] = name
            if TranslationSet.nativeReason(symbol: f.name, demangled: name) != nil {
                kind[f.address] = .native
                var c = "n_" + Self.sanitize(f.name)
                if nativeNames.contains(c) { c += String(format: "_%08X", f.address) }
                nativeNames.insert(c)
                nativeSymbol[f.address] = c
            } else {
                kind[f.address] = .translated
                decoded[f.address] = decoder.decode(f)
                if let hook = f.names.lazy.compactMap({ TranslationSet.hooks[$0] }).first { hookName[f.address] = hook }
            }
        }
        let missing = Set(TranslationSet.hooks.values).subtracting(hookName.values)
        if !missing.isEmpty {
            throw FormatError("hooked functions not found among the translated ones: \(missing.sorted().joined(separator: ", "))")
        }
    }

    static func sanitize(_ symbol: String) -> String {
        String(symbol.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
    }

    static func functionName(_ address: UInt32) -> String { String(format: "f_%08X", address) }
    func nativeName(_ address: UInt32) -> String { nativeSymbol[address] ?? String(format: "n_%08X", address) }

    /// What a direct call or jump to `target` refers to.
    enum Target {
        case translated(UInt32), native(UInt32), importStub(Int), unknown
    }

    func target(_ address: UInt32) -> Target {
        if let k = kind[address] { return k == .translated ? .translated(address) : .native(address) }
        if let i = stubImport[address] { return .importStub(i) }
        return .unknown
    }

    func cName(of target: Target) -> String? {
        switch target {
        case .translated(let a): return hookName[a] ?? Self.functionName(a)
        case .native(let a): return nativeName(a)
        case .importStub(let i): return importSymbol[i]
        case .unknown: return nil
        }
    }
}
