import Foundation

/// The arithmetic flags the translator tracks (AF is never read by the game's code).
struct FlagSet: OptionSet, Hashable {
    let rawValue: UInt8
    static let cf = FlagSet(rawValue: 1)
    static let pf = FlagSet(rawValue: 2)
    static let zf = FlagSet(rawValue: 4)
    static let sf = FlagSet(rawValue: 8)
    static let of = FlagSet(rawValue: 16)
    static let all: FlagSet = [.cf, .pf, .zf, .sf, .of]
    static let ordered: [(FlagSet, String)] = [(.cf, "cf"), (.pf, "pf"), (.zf, "zf"), (.sf, "sf"), (.of, "of")]
}

/// How a flag-setting instruction computes its flags. Only the simple kinds can be fused with a
/// following branch (the branch then compares the captured operands directly).
enum SetterKind {
    case add, sub, logic, inc, dec, neg, fcmp, other
    var fusable: Bool { self != .other }
}

struct FlagEffect {
    var reads: FlagSet = []
    var writes: FlagSet = []
    var kind: SetterKind = .other
}

enum FlagModel {
    static func conditionReads(_ cc: UInt8) -> FlagSet {
        switch cc & 0xF {
        case 0, 1: return .of
        case 2, 3: return .cf
        case 4, 5: return .zf
        case 6, 7: return [.cf, .zf]
        case 8, 9: return .sf
        case 10, 11: return .pf
        case 12, 13: return [.sf, .of]
        default: return [.zf, .sf, .of]
        }
    }

    static func effect(_ i: Instruction) -> FlagEffect {
        switch i.op {
        case .add: return FlagEffect(writes: .all, kind: .add)
        case .sub, .cmp: return FlagEffect(writes: .all, kind: .sub)
        case .and, .or, .xor, .test: return FlagEffect(writes: .all, kind: .logic)
        case .inc: return FlagEffect(writes: [.pf, .zf, .sf, .of], kind: .inc)
        case .dec: return FlagEffect(writes: [.pf, .zf, .sf, .of], kind: .dec)
        case .neg: return FlagEffect(writes: .all, kind: .neg)
        case .adc, .sbb: return FlagEffect(reads: .cf, writes: .all)
        case .ucomiss, .ucomisd, .comiss, .comisd, .fucomi, .fucomip, .fcomi, .fcomip:
            return FlagEffect(writes: .all, kind: .fcmp)
        case .shl, .shr, .sar, .shld, .shrd:
            if let count = shiftCount(i) { return count == 0 ? FlagEffect() : FlagEffect(writes: .all) }
            return FlagEffect(reads: .all, writes: .all) // count in CL may be 0: flags then keep their value
        case .rol, .ror:
            if let count = shiftCount(i) { return count == 0 ? FlagEffect() : FlagEffect(writes: [.cf, .of]) }
            return FlagEffect(reads: [.cf, .of], writes: [.cf, .of])
        case .rcl, .rcr: return FlagEffect(reads: [.cf, .of], writes: [.cf, .of])
        case .mul, .imul, .div, .idiv, .bsf, .bsr, .cmpxchg, .xadd, .cmpxchg8b, .popf: return FlagEffect(writes: .all)
        case .bt, .bts, .btr, .btc: return FlagEffect(writes: [.cf, .pf, .sf, .of]) // ZF unaffected
        case .sahf: return FlagEffect(writes: [.cf, .pf, .zf, .sf])
        case .pushf: return FlagEffect(reads: .all)
        case .lahf: return FlagEffect(reads: [.cf, .pf, .zf, .sf])
        case .stc, .clc: return FlagEffect(writes: .cf)
        case .cmc: return FlagEffect(reads: .cf, writes: .cf)
        case .jcc, .setcc, .cmovcc: return FlagEffect(reads: conditionReads(i.cond))
        case .fcmov: return FlagEffect(reads: conditionReads(i.cond))
        case .loope, .loopne: return FlagEffect(reads: .zf)
        case .scas, .cmps:
            // With a rep prefix and ECX = 0 nothing is compared and the flags keep their value.
            return (i.rep || i.repne) ? FlagEffect(reads: .all, writes: .all) : FlagEffect(writes: .all)
        case .call: return FlagEffect(writes: .all) // the callee clobbers them
        default: return FlagEffect()
        }
    }

    /// Immediate shift/rotate count after masking, or nil when the count is in CL.
    static func shiftCount(_ i: Instruction) -> UInt32? {
        guard let last = i.operands.last, case .imm(let v, _, _) = last else { return nil }
        return v & 31
    }
}

/// Basic blocks, flag liveness and the flag plan of one function.
struct FunctionPlan {
    struct Block {
        let start: UInt32
        var addresses: [UInt32] = []
        var successors: [UInt32] = []
    }

    var blocks: [Block] = []
    /// Addresses that need a C label (branch and jump-table targets).
    var labels: Set<UInt32> = []
    /// Setter address → flags it must store into the flag locals.
    var materialize: [UInt32: FlagSet] = [:]
    /// Consumer address → the setter whose captured operands it uses.
    var fusedSetter: [UInt32: UInt32] = [:]
    /// Setters with at least one fused consumer (they store their operands into capture locals).
    var capturing: Set<UInt32> = []

    init(_ f: DecodedFunction) {
        let addresses = f.sortedAddresses
        guard !addresses.isEmpty else { return }

        // Leaders and labels.
        var leaders: Set<UInt32> = [f.start]
        for (address, i) in f.instructions {
            switch i.op {
            case .jcc, .loop, .loope, .loopne, .jecxz:
                if let t = i.directTarget, f.contains(t) { leaders.insert(t); labels.insert(t) }
                leaders.insert(i.end)
            case .jmp:
                if let t = i.directTarget, f.contains(t) { leaders.insert(t); labels.insert(t) }
                if let table = f.jumpTables[address] {
                    for t in table.targets { leaders.insert(t); labels.insert(t) }
                }
                leaders.insert(i.end)
            case .ret, .ud2, .hlt, .int3:
                leaders.insert(i.end)
            default:
                break
            }
        }

        // Blocks: runs of consecutive instructions from a leader to a terminator or the next leader.
        var current: Block?
        var previousEnd: UInt32?
        for address in addresses {
            if current == nil || leaders.contains(address) || previousEnd != address {
                if let block = current { blocks.append(block) }
                current = Block(start: address)
            }
            current!.addresses.append(address)
            previousEnd = f.instructions[address]!.end
        }
        if let block = current { blocks.append(block) }

        // Successors.
        for b in blocks.indices {
            let last = f.instructions[blocks[b].addresses.last!]!
            var successors: [UInt32] = []
            switch last.op {
            case .jcc, .loop, .loope, .loopne, .jecxz:
                if let t = last.directTarget, f.contains(t) { successors.append(t) }
                successors.append(last.end)
            case .jmp:
                if let t = last.directTarget, f.contains(t) { successors.append(t) }
                if let table = f.jumpTables[last.address] { successors.append(contentsOf: table.targets) }
            case .ret, .ud2, .hlt, .int3:
                break
            default:
                successors.append(last.end)
            }
            blocks[b].successors = successors.filter { f.instructions[$0] != nil }
        }

        computeFlagPlan(f)
    }

    private mutating func computeFlagPlan(_ f: DecodedFunction) {
        let effects = f.instructions.mapValues { FlagModel.effect($0) }
        let blockIndex = Dictionary(uniqueKeysWithValues: blocks.enumerated().map { ($1.start, $0) })

        // Backward liveness per block.
        var liveIn = [FlagSet](repeating: [], count: blocks.count)
        var liveOut = [FlagSet](repeating: [], count: blocks.count)
        var changed = true
        while changed {
            changed = false
            for b in blocks.indices.reversed() {
                var out: FlagSet = []
                for s in blocks[b].successors { if let j = blockIndex[s] { out.formUnion(liveIn[j]) } }
                var live = out
                for address in blocks[b].addresses.reversed() {
                    let e = effects[address]!
                    live.subtract(e.writes)
                    live.formUnion(e.reads)
                }
                if out != liveOut[b] || live != liveIn[b] {
                    liveOut[b] = out
                    liveIn[b] = live
                    changed = true
                }
            }
        }

        // Live flags after each instruction.
        var liveAfter: [UInt32: FlagSet] = [:]
        for b in blocks.indices {
            var live = liveOut[b]
            for address in blocks[b].addresses.reversed() {
                liveAfter[address] = live
                let e = effects[address]!
                live.subtract(e.writes)
                live.formUnion(e.reads)
            }
        }

        // Forward walk per setter: fuse in-block consumers, materialize what else needs the flags.
        for b in blocks.indices {
            let addresses = blocks[b].addresses
            for (k, setterAddress) in addresses.enumerated() {
                let setter = effects[setterAddress]!
                guard !setter.writes.isEmpty else { continue }
                var pending = setter.writes.intersection(liveAfter[setterAddress]!)
                guard !pending.isEmpty else { continue }
                var need: FlagSet = []
                var writtenSince: FlagSet = []
                for address in addresses[(k + 1)...] {
                    let e = effects[address]!
                    if !e.reads.isEmpty {
                        let fromSetter = e.reads.intersection(pending)
                        if setter.kind.fusable, e.reads.isSubset(of: setter.writes), writtenSince.isDisjoint(with: e.reads),
                           !fromSetter.isEmpty {
                            fusedSetter[address] = setterAddress
                            capturing.insert(setterAddress)
                        } else {
                            need.formUnion(fromSetter)
                        }
                    }
                    pending.subtract(e.writes)
                    writtenSince.formUnion(e.writes)
                    if pending.isEmpty { break }
                }
                need.formUnion(pending.intersection(liveOut[b]))
                if !need.isEmpty { materialize[setterAddress] = need }
            }
        }
    }
}
