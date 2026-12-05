import Foundation

/// `coirecomp verify-decoder`: decodes every function by following its branches and compares each
/// instruction with Apple's objdump, the independent oracle. Prints mismatches grouped by mnemonic.
///
///     objdump -d --no-show-raw-insn --section=__text "<binary>" > objdump.txt
///     coirecomp verify-decoder "<app>" objdump.txt
enum DecoderVerify {
    static func normalize(_ text: Substring) -> String {
        var s = String(text)
        if let comment = s.range(of: "##") { s = String(s[..<comment.lowerBound]) }
        while let open = s.range(of: " <"), let close = s.range(of: ">", range: open.upperBound ..< s.endIndex) {
            s.removeSubrange(open.lowerBound ..< close.upperBound)
        }
        return s.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    static func parseObjdump(_ path: String) throws -> [UInt32: String] {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        var result: [UInt32: String] = [:]
        var pendingPrefix: (address: UInt32, text: String)?
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.drop { $0 == " " }
            guard let colon = trimmed.firstIndex(of: ":"),
                  let address = UInt32(trimmed[..<colon], radix: 16) else { continue }
            let body = normalize(trimmed[trimmed.index(after: colon)...])
            guard !body.isEmpty else { continue }
            if body == "lock" || body == "rep" || body == "repne" || body == "data16" {
                pendingPrefix = (address, body)
                continue
            }
            if let prefix = pendingPrefix {
                result[prefix.address] = prefix.text + " " + body
                pendingPrefix = nil
            } else {
                result[address] = body
            }
        }
        return result
    }

    static func run(file: MachOFile, objdumpPath: String, sampleLimit: Int = 4) throws {
        let reference = try parseObjdump(objdumpPath)
        let functions = try FunctionTable(file: file)
        let memory = GuestBytes(file: file)
        let functionDecoder = FunctionDecoder(decoder: X86Decoder(memory: memory), memory: memory)

        var compared = 0, matched = 0, missingReference = 0
        var mismatches: [String: (count: Int, samples: [String])] = [:]
        var errors: [String: (count: Int, samples: [String])] = [:]
        var tables = 0, pcTables = 0, unboundedTables = 0, unresolved = 0, fallOffs = 0, picLabels = 0
        var unresolvedSamples: [String] = []
        var fallOffByPrevious: [String: (count: Int, samples: [String])] = [:]
        var externalConditional = 0, externalToMidFunction = 0
        var midFunctionSamples: [String] = []
        let functionStarts = Set(functions.functions.map(\.address))

        for f in functions.functions {
            let decoded = functionDecoder.decode(f)
            tables += decoded.jumpTables.count
            pcTables += decoded.jumpTables.values.filter(\.pcRelative).count
            unboundedTables += decoded.jumpTables.values.filter(\.unbounded).count
            unresolved += decoded.unresolvedJumps.count
            fallOffs += decoded.fallOffEnds.count
            picLabels += decoded.picLabels.count
            for address in decoded.unresolvedJumps where unresolvedSamples.count < 40 {
                unresolvedSamples.append(String(format: "0x%08X %@ in %@", address,
                                                ATTPrinter.text(decoded.instructions[address]!), f.name))
            }
            for address in decoded.fallOffEnds {
                guard let last = decoded.instructions[address] else { continue }
                var key = ATTPrinter.mnemonic(last)
                if last.op == .call, let target = last.directTarget { key += " " + (functions.function(containing: target)?.name ?? "?") }
                var entry = fallOffByPrevious[key, default: (0, [])]
                entry.count += 1
                if entry.samples.count < 2 { entry.samples.append(String(format: "0x%08X in %@ -> next %@", address, f.name,
                    functions.function(containing: decoded.end)?.name ?? "?")) }
                fallOffByPrevious[key] = entry
            }
            for jump in decoded.externalJumps {
                if decoded.instructions[jump.from]?.op == .jcc { externalConditional += 1 }
                if !functionStarts.contains(jump.to) {
                    externalToMidFunction += 1
                    if midFunctionSamples.count < 10 {
                        midFunctionSamples.append(String(format: "0x%08X in %@ -> 0x%08X (%@)", jump.from, f.name, jump.to,
                            functions.function(containing: jump.to)?.name ?? "?"))
                    }
                }
            }
            for error in decoded.errors {
                let key = error.message.components(separatedBy: " [").first ?? error.message
                var entry = errors[key, default: (0, [])]
                entry.count += 1
                if entry.samples.count < sampleLimit { entry.samples.append("\(error) in \(f.name)") }
                errors[key] = entry
            }
            for (address, instruction) in decoded.instructions {
                guard let expected = reference[address] else { missingReference += 1; continue }
                compared += 1
                let mine = ATTPrinter.text(instruction)
                if mine == expected { matched += 1; continue }
                let key = ATTPrinter.mnemonic(instruction)
                var entry = mismatches[key, default: (0, [])]
                entry.count += 1
                if entry.samples.count < sampleLimit {
                    entry.samples.append(String(format: "0x%08X  mine: %@   objdump: %@", address, mine, expected))
                }
                mismatches[key] = entry
            }
        }

        print("functions            \(functions.functions.count)")
        print("instructions decoded \(compared + missingReference) (\(missingReference) at addresses objdump did not list)")
        print("matching objdump     \(matched) of \(compared)")
        print("jump tables          \(tables) (\(pcTables) PIC-relative, \(unboundedTables) unbounded); unresolved indirect jumps \(unresolved); PIC labels \(picLabels); fall-off ends \(fallOffs)")
        if !errors.isEmpty {
            print("decode errors")
            for (key, value) in errors.sorted(by: { $0.value.count > $1.value.count }) {
                print("  \(value.count)  \(key)")
                value.samples.forEach { print("      \($0)") }
            }
        }
        if !mismatches.isEmpty {
            print("mismatches by mnemonic")
            for (key, value) in mismatches.sorted(by: { $0.value.count > $1.value.count }) {
                print("  \(value.count)  \(key)")
                value.samples.forEach { print("      \($0)") }
            }
        }
        print("jumps leaving their function: \(externalConditional) conditional; \(externalToMidFunction) into the middle of another function")
        midFunctionSamples.forEach { print("  \($0)") }
        print("fall-off ends by the instruction before")
        for (key, value) in fallOffByPrevious.sorted(by: { $0.value.count > $1.value.count }).prefix(25) {
            print("  \(value.count)  \(key)")
            value.samples.forEach { print("      \($0)") }
        }
        if !unresolvedSamples.isEmpty {
            print("unresolved indirect jumps (samples)")
            unresolvedSamples.forEach { print("  \($0)") }
        }
    }
}
