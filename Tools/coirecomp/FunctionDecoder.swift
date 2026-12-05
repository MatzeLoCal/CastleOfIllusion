import Foundation

/// A switch jump table found in a function.
struct JumpTable {
    /// Address of the indirect `jmp`.
    let jumpAddress: UInt32
    let tableAddress: UInt32
    let targets: [UInt32]
    /// true when entries are offsets from a PIC base instead of absolute addresses.
    let pcRelative: Bool
    /// true when no bound check was found and the table was read until an entry left the function.
    let unbounded: Bool
}

/// All instructions of one function reachable from its entry, found by following branches.
struct DecodedFunction {
    let function: FunctionTable.Function
    var instructions: [UInt32: Instruction] = [:]
    var jumpTables: [UInt32: JumpTable] = [:]
    /// Indirect jumps that are not a recognised jump table (treated as dispatched tail calls).
    var unresolvedJumps: [UInt32] = []
    /// Addresses of `call next` / `pop` PIC-base idioms (the address pushed and popped).
    var picLabels: Set<UInt32> = []
    var errors: [DecodeError] = []
    /// Instructions after which execution runs past the function's last byte.
    var fallOffEnds: [UInt32] = []
    /// Direct jumps (conditional or not) that leave the function: tail calls. (from, to)
    var externalJumps: [(from: UInt32, to: UInt32)] = []

    var start: UInt32 { function.address }
    var end: UInt32 { function.address &+ function.size }
    func contains(_ address: UInt32) -> Bool { address >= start && address < end }

    var sortedAddresses: [UInt32] { instructions.keys.sorted() }
}

struct FunctionDecoder {
    let decoder: X86Decoder
    let memory: GuestBytes

    func decode(_ function: FunctionTable.Function) -> DecodedFunction {
        var result = DecodedFunction(function: function)
        var worklist: [UInt32] = [function.address]

        while let entry = worklist.popLast() {
            var address = entry
            var history: [Instruction] = []
            while true {
                if result.instructions[address] != nil { break }
                guard result.contains(address) else {
                    result.fallOffEnds.append(history.last?.address ?? address)
                    break
                }
                let instruction: Instruction
                do {
                    instruction = try decoder.decode(at: address)
                } catch let error as DecodeError {
                    result.errors.append(error)
                    break
                } catch {
                    result.errors.append(DecodeError(address: address, message: "\(error)"))
                    break
                }
                result.instructions[address] = instruction
                history.append(instruction)
                if history.count > 12 { history.removeFirst() }

                switch instruction.op {
                case .jcc, .loop, .loope, .loopne, .jecxz:
                    if let target = instruction.directTarget {
                        if result.contains(target) { worklist.append(target) }
                        else { result.externalJumps.append((instruction.address, target)) }
                    }
                case .jmp:
                    if let target = instruction.directTarget {
                        if result.contains(target) { worklist.append(target) }
                        else { result.externalJumps.append((instruction.address, target)) }
                    } else if let table = resolveJumpTable(instruction, history: history, in: result) {
                        result.jumpTables[instruction.address] = table
                        worklist.append(contentsOf: table.targets)
                    } else {
                        result.unresolvedJumps.append(instruction.address)
                    }
                case .call:
                    if instruction.directTarget == instruction.end { result.picLabels.insert(instruction.end) }
                default:
                    break
                }
                if instruction.op == .jmp || instruction.op == .ret || instruction.op == .ud2 || instruction.op == .hlt {
                    break
                }
                address = instruction.end
            }
        }
        return result
    }

    /// Recognises the switch forms clang emitted. The jump register is followed backwards through the
    /// current straight-line run to its definition:
    ///   absolute:   jmpl *TABLE(,%i,4)
    ///   PIC load:   movl OFF(%b,%i,4), %t ; addl %b, %t ; ... jmpl *%t
    ///   PIC add:    addl OFF(%t,%i,4), %t ; ... jmpl *%t          (%t holds the PIC base)
    ///   via stack:  movl %t, SLOT ; ... jmpl *SLOT                (then one of the PIC forms for %t)
    /// PIC entries are offsets from the function's `call next/pop` label; with several labels, the one
    /// whose table lands entirely inside the function is taken. The entry count comes from a
    /// `cmp $N, %i ; ja/jae` on the same index register; without one the table is read until an entry
    /// leaves the function (counted as unbounded in the report).
    private func resolveJumpTable(_ jump: Instruction, history: [Instruction], in function: DecodedFunction) -> JumpTable? {
        guard let target = jump.operands.first else { return nil }
        var i = history.count - 2
        let t: UInt8
        switch target {
        case .mem(let m) where m.base == nil && m.index != nil && m.scale == 4:
            let count = boundCount(history, index: m.index!, before: history.count - 1)
            return readTable(UInt32(bitPattern: m.disp), count: count, base: nil, jump: jump, function: function)
        case .mem(let slot):
            // Find the store of the target into this stack slot.
            var found: UInt8?
            while i >= 0 {
                let h = history[i]
                i -= 1
                if h.op == .mov, h.operands.first == .mem(slot), case .reg(.gp32, let r) = h.operands[1] { found = r; break }
                if h.op == .call { return nil }
            }
            guard let found else { return nil }
            t = found
        case .reg(.gp32, let r):
            t = r
        default:
            return nil
        }
        guard !function.picLabels.isEmpty else { return nil }

        while i >= 0 {
            let h = history[i]
            if h.op == .add, h.operands.first == .reg(.gp32, t) {
                if case .mem(let m) = h.operands[1], m.base == t, let index = m.index, m.scale == 4 {
                    return picTable(offset: m.disp, index: index, at: i, history: history, jump: jump, function: function)
                }
                if case .reg(.gp32, let b) = h.operands[1] {
                    var j = i - 1
                    while j >= 0 {
                        let load = history[j]
                        if load.op == .mov, load.operands.first == .reg(.gp32, t), case .mem(let m) = load.operands[1],
                           m.base == b, let index = m.index, m.scale == 4 {
                            return picTable(offset: m.disp, index: index, at: j, history: history, jump: jump, function: function)
                        }
                        if writes(load, register: t) || writes(load, register: b) { return nil }
                        j -= 1
                    }
                }
                return nil
            }
            if writes(h, register: t) { return nil }
            i -= 1
        }
        return nil
    }

    private func picTable(offset: Int32, index: UInt8, at position: Int, history: [Instruction],
                          jump: Instruction, function: DecodedFunction) -> JumpTable? {
        let count = boundCount(history, index: index, before: position)
        let found = function.picLabels.sorted().compactMap {
            readTable($0 &+ UInt32(bitPattern: offset), count: count, base: $0, jump: jump, function: function)
        }
        return found.count == 1 ? found[0] : nil
    }

    /// Conservative: does `instruction` write the 32-bit register `r`? (Calls clobber everything.)
    private func writes(_ instruction: Instruction, register r: UInt8) -> Bool {
        if instruction.op == .call { return true }
        if [.cmp, .test, .push].contains(instruction.op) { return false }
        guard case .reg(let cls, let n) = instruction.operands.first else { return false }
        switch cls {
        case .gp32, .gp16: return n == r
        case .gp8: return r < 4 && (n & 3) == r
        default: return false
        }
    }

    /// Entry count from the nearest `cmp $N, %r ; ja/jae` before `position`, if %r is the table index
    /// (or was copied to or from it in between).
    private func boundCount(_ history: [Instruction], index: UInt8, before position: Int) -> Int? {
        var i = position - 1
        while i > 0 {
            let branch = history[i]
            if branch.op == .jcc, branch.cond == 7 || branch.cond == 3 { // ja / jae
                let compare = history[i - 1]
                guard compare.op == .cmp, case .reg(.gp32, let r) = compare.operands[0],
                      case .imm(let n, _, _) = compare.operands[1] else { return nil }
                var related = r == index
                if !related {
                    for h in history[i ..< position] where h.op == .mov {
                        if (h.operands[0] == .reg(.gp32, index) && h.operands[1] == .reg(.gp32, r))
                            || (h.operands[0] == .reg(.gp32, r) && h.operands[1] == .reg(.gp32, index)) { related = true }
                    }
                }
                return related ? Int(n) + (branch.cond == 7 ? 1 : 0) : nil
            }
            if writes(branch, register: index) && branch.op != .mov { return nil }
            i -= 1
        }
        return nil
    }

    private func readTable(_ table: UInt32, count: Int?, base: UInt32?, jump: Instruction, function: DecodedFunction) -> JumpTable? {
        var targets: [UInt32] = []
        let limit = count ?? 512
        guard limit > 0, limit <= 4096 else { return nil }
        for i in 0 ..< limit {
            guard let entry = memory.u32(table &+ UInt32(i * 4)) else { break }
            let target = base.map { $0 &+ entry } ?? entry
            guard function.contains(target) else {
                if count != nil { return nil } // a bounded table must be entirely inside the function
                break
            }
            targets.append(target)
        }
        guard !targets.isEmpty else { return nil }
        return JumpTable(jumpAddress: jump.address, tableAddress: table, targets: targets, pcRelative: base != nil,
                         unbounded: count == nil)
    }
}
