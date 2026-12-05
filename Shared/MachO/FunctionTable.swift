import Foundation

/// The functions of the original binary's `__TEXT,__text`, taken from its (unstripped) symbol table.
///
/// The binary keeps a name for every function, so function starts come from symbols, and a
/// function's size runs to the next symbol in the section. Aliases (several names for one address)
/// collapse into one entry that keeps every name.
struct FunctionTable {
    struct Function {
        let address: UInt32
        let size: UInt32
        /// The first name is the preferred one: an external symbol if there is one.
        let names: [String]
        var name: String { names[0] }
    }

    let functions: [Function]
    let textSection: MachOSection
    /// Every section holding function code: __text plus extra code sections such as tcmalloc's
    /// `google_malloc` (instruction attributes set, not the dyld stubs).
    let codeSections: [MachOSection]

    init(file: MachOFile) throws {
        guard let text = file.section("__TEXT", "__text") else {
            throw FormatError("the binary has no __TEXT,__text section")
        }
        textSection = text
        codeSections = file.sections.filter {
            // google_malloc carries no instruction attribute, but holds tcmalloc's tc_calloc/tc_realloc.
            $0.segmentName == "__TEXT" && ($0.flags & 0x8000_0400 != 0 || $0.name == "google_malloc")
                && $0.type != MachO.sSymbolStubs && $0.name != "__stub_helper" && $0.size > 0
        }
        var namesByAddress: [UInt32: [(name: String, external: Bool)]] = [:]
        for symbol in file.symbols where symbol.isDefinedInSection && !symbol.name.isEmpty {
            guard codeSections.contains(where: { $0.contains(symbol.value) }) else { continue }
            namesByAddress[symbol.value, default: []].append((symbol.name, symbol.isExternal))
        }
        let starts = namesByAddress.keys.sorted()
        var result: [Function] = []
        result.reserveCapacity(starts.count)
        let sections = codeSections
        for (i, start) in starts.enumerated() {
            // A function runs to the next symbol or to the end of its section, whichever comes first.
            let sectionEnd = sections.first { $0.contains(start) }!.endAddress
            let end = min(i + 1 < starts.count ? UInt64(starts[i + 1]) : sectionEnd, sectionEnd)
            let names = namesByAddress[start]!
                .sorted { ($0.external ? 0 : 1, $0.name) < ($1.external ? 0 : 1, $1.name) }
                .map(\.name)
            result.append(Function(address: start, size: UInt32(end - UInt64(start)), names: names))
        }
        functions = result
    }

    /// The function whose range holds `address`, by binary search.
    func function(containing address: UInt32) -> Function? {
        var low = 0
        var high = functions.count - 1
        while low <= high {
            let mid = (low + high) / 2
            let f = functions[mid]
            if address < f.address { high = mid - 1 }
            else if UInt64(address) >= UInt64(f.address) + UInt64(f.size) { low = mid + 1 }
            else { return f }
        }
        return nil
    }
}

/// C++ symbol demangling through the system's libc++abi, looked up at run time so no header is needed.
enum CxxDemangler {
    private typealias DemangleFunction = @convention(c) (
        UnsafePointer<CChar>, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int32>?
    ) -> UnsafeMutablePointer<CChar>?

    private static let demangle: DemangleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__cxa_demangle") else { return nil }
        return unsafeBitCast(symbol, to: DemangleFunction.self)
    }()

    /// Demangles a Mach-O symbol name (which carries an extra leading underscore). Returns the input
    /// unchanged when it is not a C++ name.
    static func demangled(_ symbolName: String) -> String {
        guard symbolName.hasPrefix("__Z"), let demangle else { return symbolName }
        var status: Int32 = 0
        let result = String(symbolName.dropFirst()).withCString { demangle($0, nil, nil, &status) }
        guard let result, status == 0 else { return symbolName }
        defer { free(result) }
        return String(cString: result)
    }
}
