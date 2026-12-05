import Foundation

// coirecomp — the recompiler for the original Castle of Illusion binary.
//
// Milestone 1 provides the inspection commands on top of the shared Mach-O parser. The translation
// to C (milestone 2) is added here; it reads the user's own binary at build time, so no original
// code ever sits in the source tree.

let usage = """
    usage: coirecomp info <Castle of Illusion.app | binary>
           coirecomp functions <Castle of Illusion.app | binary> [-o functions.csv]
           coirecomp verify-decoder <Castle of Illusion.app | binary> <objdump -d output>
           coirecomp generate <Castle of Illusion.app | binary> <output directory> [--shards N] [--comments]
           coirecomp emit <Castle of Illusion.app | binary> <function name | 0xADDRESS>
    """

func standardError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Accepts the app bundle or the binary itself.
func binaryURL(for path: String) throws -> URL {
    let url = URL(filePath: (path as NSString).expandingTildeInPath)
    guard url.pathExtension == "app" else { return url }
    let info = url.appending(path: "Contents/Info.plist")
    guard let plist = NSDictionary(contentsOf: info), let executable = plist["CFBundleExecutable"] as? String else {
        throw FormatError("\(url.path) has no readable Info.plist")
    }
    return url.appending(path: "Contents/MacOS").appending(path: executable)
}

func hex(_ value: UInt32) -> String { String(format: "0x%08X", value) }

func info(_ file: MachOFile) throws {
    let functions = try FunctionTable(file: file)
    print("file        \(file.url.path)")
    print("type        i386, file type \(file.fileType), flags \(String(format: "0x%X", file.flags))")
    print("entry       \(file.entryPoint.map(hex) ?? "none") (\(file.entryPointSource))")
    print("segments")
    for s in file.segments {
        print("  \(s.name.padding(toLength: 14, withPad: " ", startingAt: 0)) \(hex(s.vmAddress)) size \(s.vmSize) file \(s.fileSize)")
        for section in s.sections {
            print("      \(section.name.padding(toLength: 18, withPad: " ", startingAt: 0)) \(hex(section.address)) \(section.size)")
        }
    }
    let defined = file.symbols.filter(\.isDefinedInSection).count
    let undefined = file.symbols.filter(\.isUndefined).count
    print("symbols     \(file.symbols.count) (\(defined) defined, \(undefined) undefined)")
    print("libraries   \(file.libraries.count)")
    let bindingCounts = Dictionary(grouping: file.bindings, by: \.kind).mapValues(\.count)
    print("bindings    non-lazy \(bindingCounts[.nonLazy] ?? 0), lazy \(bindingCounts[.lazy] ?? 0), weak \(bindingCounts[.weak] ?? 0)")
    print("functions   \(functions.functions.count) in __text (\(functions.textSection.size) bytes)")

    var byNamespace: [String: (count: Int, bytes: Int)] = [:]
    for f in functions.functions {
        let demangled = CxxDemangler.demangled(f.name)
        let head = demangled.split(separator: "(", maxSplits: 1).first.map(String.init) ?? demangled
        let namespace = head.contains("::") ? String(head.prefix { $0 != ":" }) : (f.name.hasPrefix("__Z") ? "(c++)" : "(c / objc)")
        byNamespace[namespace, default: (0, 0)].count += 1
        byNamespace[namespace, default: (0, 0)].bytes += Int(f.size)
    }
    print("largest groups by code size")
    for (namespace, value) in byNamespace.sorted(by: { $0.value.bytes > $1.value.bytes }).prefix(20) {
        print("  \(namespace.padding(toLength: 26, withPad: " ", startingAt: 0)) \(String(value.count).padding(toLength: 6, withPad: " ", startingAt: 0)) functions \(value.bytes) bytes")
    }
}

func functionsCSV(_ file: MachOFile, outputPath: String?) throws {
    let functions = try FunctionTable(file: file)
    func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
    var lines = ["address,size,name,demangled,aliases"]
    lines.reserveCapacity(functions.functions.count + 1)
    for f in functions.functions {
        lines.append([hex(f.address), String(f.size), quoted(f.name), quoted(CxxDemangler.demangled(f.name)),
                      quoted(f.names.dropFirst().joined(separator: " "))].joined(separator: ","))
    }
    let text = lines.joined(separator: "\n") + "\n"
    if let outputPath {
        try text.write(toFile: (outputPath as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
        print("wrote \(functions.functions.count) functions to \(outputPath)")
    } else {
        print(text, terminator: "")
    }
}

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count >= 2 else {
    standardError(usage)
    exit(2)
}
do {
    let file = try MachOFile(url: try binaryURL(for: arguments[1]))
    switch arguments[0] {
    case "info":
        try info(file)
    case "functions":
        let outputIndex = arguments.firstIndex(of: "-o")
        try functionsCSV(file, outputPath: outputIndex.flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil })
    case "generate":
        // coirecomp generate <app> <output directory> [--shards N] [--comments]
        guard arguments.count >= 3 else { standardError(usage); exit(2) }
        let shards = arguments.firstIndex(of: "--shards").flatMap { $0 + 1 < arguments.count ? Int(arguments[$0 + 1]) : nil }
        try Generator.run(file: file, outputDirectory: URL(filePath: arguments[2]),
                          shardCount: shards ?? Generator.defaultShardCount,
                          withComments: arguments.contains("--comments"))
    case "emit":
        // coirecomp emit <app> <function name or 0xADDRESS>: one function's C, with instruction comments
        guard arguments.count >= 3 else { standardError(usage); exit(2) }
        let program = try Program(file: file)
        let wanted = arguments[2]
        let match = program.functions.functions.first {
            $0.names.contains(wanted) || String(format: "0x%08X", $0.address).caseInsensitiveCompare(wanted) == .orderedSame
                || (program.demangled[$0.address] ?? "").hasPrefix(wanted)
        }
        guard let f = match, let decoded = program.decoded[f.address] else {
            standardError("coirecomp: no translated function matches \(wanted)")
            exit(1)
        }
        print(FunctionEmitter(program: program, function: decoded, withComments: true).emit())
    case "imports":
        // coirecomp imports <binary>: every import with its library and where its slots are
        let list = ImportList(file: file)
        var places: [Int: Set<String>] = [:]
        for b in file.bindings where b.kind != .weak {
            guard let index = list.index(library: b.library, symbol: b.symbolName) else { continue }
            let section = file.sections.first { $0.contains(b.address) }.map { "\($0.segmentName),\($0.name)" } ?? "?"
            places[index, default: []].insert(section + (b.addend != 0 ? "+\(b.addend)" : ""))
        }
        for e in list.entries {
            print("\(e.index)\t\(e.symbolName)\t\((e.library as NSString).lastPathComponent)\t\(places[e.index, default: []].sorted().joined(separator: " "))")
        }
    case "verify-decoder":
        guard arguments.count >= 3 else { standardError(usage); exit(2) }
        try DecoderVerify.run(file: file, objdumpPath: arguments[2])
    default:
        standardError(usage)
        exit(2)
    }
} catch {
    standardError("coirecomp: \(error)")
    exit(1)
}
