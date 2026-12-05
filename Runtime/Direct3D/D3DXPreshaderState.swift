import Foundation

/// A preshader ready to run: its tables laid out in one float array, every operand resolved to an
/// index into it.
///
/// The effect fills the input table from its parameters (laid out by the preshader's own constant
/// table, like shader constants), calls `run()`, and copies the output ranges into the shader's
/// constant registers. Semantics follow D3D9 and Feral's evaluator: `rsq` and `log` use the
/// absolute value, `cmp` selects on `>= 0`, bool and int outputs are truncated floats.
struct D3DXPreshaderState {
    private struct Step {
        var operation: D3DXPreshader.Operation
        var components: Int
        var a: Int
        var b: Int
        var c: Int
        var out: Int
    }

    let preshader: D3DXPreshader
    private(set) var storage: [Float]
    private let steps: [Step]
    let inputBase: Int
    let inputCount: Int
    let floatOutBase: Int
    let boolOutBase: Int
    let intOutBase: Int

    init(_ preshader: D3DXPreshader) {
        self.preshader = preshader
        func used(_ table: D3DXPreshader.Table) -> Int {
            var end = 0
            for instruction in preshader.program {
                let width = instruction.components
                for operand in instruction.inputs where operand.table == table { end = max(end, operand.offset + width) }
                if instruction.output.table == table { end = max(end, instruction.output.offset + width) }
            }
            return end
        }
        func rangeEnd(_ ranges: [D3DXPreshader.Range]) -> Int { ranges.map { 4 * ($0.first + $0.count) }.max() ?? 0 }
        let inputEnd = preshader.inputs.constants.filter { $0.registerSet == .float4 }
            .map { 4 * ($0.registerIndex + $0.registerCount) }.max() ?? 0

        let literalCount = max(preshader.literals.count, used(.literal))
        let inputCount = max(inputEnd, used(.input))
        self.inputCount = inputCount
        let tempCount = max(preshader.tempCount, used(.temp))
        let floatCount = max(rangeEnd(preshader.floatRanges), used(.floatOut))
        let boolCount = max(rangeEnd(preshader.boolRanges), used(.boolOut))
        let intCount = max(rangeEnd(preshader.intRanges), used(.intOut))

        let inputBase = literalCount
        let tempBase = inputBase + inputCount
        let floatOutBase = tempBase + tempCount
        let boolOutBase = floatOutBase + floatCount
        let intOutBase = boolOutBase + boolCount
        self.inputBase = inputBase
        self.floatOutBase = floatOutBase
        self.boolOutBase = boolOutBase
        self.intOutBase = intOutBase
        storage = [Float](repeating: 0, count: intOutBase + intCount)
        for (k, literal) in preshader.literals.enumerated() { storage[k] = literal }

        func index(_ operand: D3DXPreshader.Operand) -> Int {
            switch operand.table {
            case .literal: return operand.offset
            case .input: return inputBase + operand.offset
            case .temp: return tempBase + operand.offset
            case .floatOut: return floatOutBase + operand.offset
            case .boolOut: return boolOutBase + operand.offset
            case .intOut: return intOutBase + operand.offset
            }
        }
        steps = preshader.program.map { instruction in
            let inputs = instruction.inputs.map(index)
            return Step(operation: instruction.operation, components: min(instruction.components, 4),
                        a: inputs.count > 0 ? inputs[0] : 0, b: inputs.count > 1 ? inputs[1] : 0,
                        c: inputs.count > 2 ? inputs[2] : 0, out: index(instruction.output))
        }
    }

    /// The input table, 4 floats per register, for the effect to fill.
    mutating func withInput<R>(_ body: (UnsafeMutableBufferPointer<Float>) -> R) -> R {
        let base = inputBase, count = inputCount
        return storage.withUnsafeMutableBufferPointer { all in
            body(UnsafeMutableBufferPointer(rebasing: all[base ..< base + count]))
        }
    }

    mutating func run() {
        storage.withUnsafeMutableBufferPointer { buffer in
            let m = buffer.baseAddress!
            var result: (Float, Float, Float, Float) = (0, 0, 0, 0)
            for step in steps {
                let n = step.components
                // Compute into `result` first: an output may overlap its inputs.
                withUnsafeMutableBytes(of: &result) { raw in
                    let r = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                    switch step.operation {
                    case .mov: for c in 0 ..< n { r[c] = m[step.a + c] }
                    case .neg: for c in 0 ..< n { r[c] = -m[step.a + c] }
                    case .rcp: for c in 0 ..< n { r[c] = 1 / m[step.a + c] }
                    case .frc: for c in 0 ..< n { let x = m[step.a + c]; r[c] = x - x.rounded(.down) }
                    case .exp: for c in 0 ..< n { r[c] = exp2f(m[step.a + c]) }
                    case .log: for c in 0 ..< n { r[c] = log2f(abs(m[step.a + c])) }
                    case .rsq: for c in 0 ..< n { r[c] = 1 / abs(m[step.a + c]).squareRoot() }
                    case .sin: for c in 0 ..< n { r[c] = sinf(m[step.a + c]) }
                    case .cos: for c in 0 ..< n { r[c] = cosf(m[step.a + c]) }
                    case .min: for c in 0 ..< n { r[c] = Swift.min(m[step.a + c], m[step.b + c]) }
                    case .max: for c in 0 ..< n { r[c] = Swift.max(m[step.a + c], m[step.b + c]) }
                    case .lt: for c in 0 ..< n { r[c] = m[step.a + c] < m[step.b + c] ? 1 : 0 }
                    case .ge: for c in 0 ..< n { r[c] = m[step.a + c] >= m[step.b + c] ? 1 : 0 }
                    case .add: for c in 0 ..< n { r[c] = m[step.a + c] + m[step.b + c] }
                    case .mul: for c in 0 ..< n { r[c] = m[step.a + c] * m[step.b + c] }
                    case .minScalar: for c in 0 ..< n { r[c] = Swift.min(m[step.a], m[step.b + c]) }
                    case .maxScalar: for c in 0 ..< n { r[c] = Swift.max(m[step.a], m[step.b + c]) }
                    case .ltScalar: for c in 0 ..< n { r[c] = m[step.a] < m[step.b + c] ? 1 : 0 }
                    case .geScalar: for c in 0 ..< n { r[c] = m[step.a] >= m[step.b + c] ? 1 : 0 }
                    case .addScalar: for c in 0 ..< n { r[c] = m[step.a] + m[step.b + c] }
                    case .mulScalar: for c in 0 ..< n { r[c] = m[step.a] * m[step.b + c] }
                    case .cmp: for c in 0 ..< n { r[c] = m[step.a + c] >= 0 ? m[step.b + c] : m[step.c + c] }
                    case .dot:
                        var sum: Float = 0
                        for c in 0 ..< n { sum += m[step.a + c] * m[step.b + c] }
                        r[0] = sum
                    }
                    let written = step.operation == .dot ? 1 : n
                    for c in 0 ..< written { m[step.out + c] = r[c] }
                }
            }
        }
    }

    /// Copies every declared output range into a shader's register files (no allocation). Bool and
    /// int outputs are truncated floats, as Feral's RunPreshader does.
    func copyOutputs(floats: UnsafeMutableBufferPointer<Float>, ints: UnsafeMutableBufferPointer<Int32>,
                     bools: UnsafeMutableBufferPointer<Int32>) {
        storage.withUnsafeBufferPointer { s in
            for range in preshader.floatRanges {
                var r = range.first
                while r < range.first + range.count, 4 * r + 3 < floats.count {
                    for c in 0 ..< 4 { floats[4 * r + c] = s[floatOutBase + 4 * r + c] }
                    r += 1
                }
            }
            for range in preshader.boolRanges {
                var r = range.first
                while r < range.first + range.count, r < bools.count {
                    let x = s[boolOutBase + 4 * r]
                    bools[r] = x >= 1 || x <= -1 ? 1 : 0
                    r += 1
                }
            }
            for range in preshader.intRanges {
                var r = range.first
                while r < range.first + range.count, 4 * r + 3 < ints.count {
                    for c in 0 ..< 4 { ints[4 * r + c] = D3DXUploadPlan.int32(s[intOutBase + 4 * r + c]) }
                    r += 1
                }
            }
        }
    }
}
