import Foundation
import Metal

/// Remembers the render pipelines the game needed and builds them in the background in later runs.
///
/// A pipeline depends on the vertex declaration, formats and blend state, so it cannot be guessed
/// before its first draw. On a run with an empty system Metal cache, a level's first frame built
/// about 36 of them (~0.4 s). Every pipeline built on the game thread is appended to a manifest; at
/// start-up, as soon as both shaders of a recorded pipeline exist (they come from the game's
/// effects, created during the logos or a level's loading), it is built on the background queue.
///
/// Manifests: one shipped with the app (`PipelineManifest.txt`, recorded from the menus, level 1
/// and the castle hub) and one learned per user (`<writable>/pipelines.txt`). A line identifies the
/// shaders by a hash of their bytecode, so it stays valid across runs:
///
///     v1 <vs hash> <ps hash> <alpha test> <depth format> <stencil format> <4 colour formats>
///        <blend: enabled,src,dst,op,srcA,dstA,opA,mask> <attributes reg:fmt:off:buf;…> <strides buf:stride;…>
///        <attribute kinds reg:f|u|s;…> [s<samples>, only when more than 1]
enum PipelineWarmer {
    private struct Record {
        var line: String
        var vertexHash: UInt64
        var pixelHash: UInt64
        var key: PipelineKey   // shader ids filled in when the shaders exist
    }

    nonisolated(unsafe) private static var records: [Record] = []
    nonisolated(unsafe) private static var recordsByShader: [UInt64: [Int]] = [:]
    nonisolated(unsafe) private static var scheduled: Set<Int> = []
    nonisolated(unsafe) private static var shaders: [UInt64: D3DShaderObject] = [:]
    nonisolated(unsafe) private static var knownLines: Set<String> = []
    nonisolated(unsafe) private static var loaded = false
    nonisolated(unsafe) static var recordedCount = 0

    private static var learnedPath: String {
        var buffer = [CChar](repeating: 0, count: 1400)
        coi_host_path("pipelines.txt", &buffer, buffer.count, 1)
        return String(cString: buffer)
    }

    private static func load() {
        guard !loaded else { return }
        loaded = true
        var texts: [String] = []
        if let url = Bundle.main.url(forResource: "PipelineManifest", withExtension: "txt"),
           let text = try? String(contentsOf: url, encoding: .utf8) { texts.append(text) }
        if let text = try? String(contentsOfFile: learnedPath, encoding: .utf8) { texts.append(text) }
        for text in texts {
            for line in text.split(separator: "\n") {
                let line = String(line)
                guard !knownLines.contains(line), let record = parse(line) else { continue }
                knownLines.insert(line)
                recordsByShader[record.vertexHash, default: []].append(records.count)
                recordsByShader[record.pixelHash, default: []].append(records.count)
                records.append(record)
            }
        }
        if !records.isEmpty { coi_log_text("Direct3D: pipeline manifest: \(records.count) pipelines to warm") }
    }

    /// A shader object exists (game thread): warm every recorded pipeline it completes.
    static func shaderCreated(_ shader: D3DShaderObject) {
        load()
        shaders[shader.contentHash] = shader
        for index in recordsByShader[shader.contentHash] ?? [] where !scheduled.contains(index) {
            let record = records[index]
            guard let vs = shaders[record.vertexHash], let ps = shaders[record.pixelHash],
                  vs.kind == .vertexShader, ps.kind == .pixelShader else { continue }
            scheduled.insert(index)
            var key = record.key
            key.vertexShader = vs.contentID
            key.pixelShader = ps.contentID
            D3DPipelineCache.warm(key, vertex: vs, pixel: ps)
        }
    }

    /// A pipeline was built on the game thread: remember it for the next run.
    static func record(_ key: PipelineKey, vertex: D3DShaderObject, pixel: D3DShaderObject) {
        load()
        let line = serialize(key, vertex.contentHash, pixel.contentHash)
        guard !knownLines.contains(line) else {
            LogOnce.log("known-\(line)", "Direct3D: a recorded pipeline was built on the game thread: \(line)")
            return
        }
        knownLines.insert(line)
        recordedCount += 1
        let path = learnedPath
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data((line + "\n").utf8))
            try? handle.close()
        }
    }

    // MARK: Lines

    private static func serialize(_ k: PipelineKey, _ vs: UInt64, _ ps: UInt64) -> String {
        let b = k.blend
        let blend = [b.enabled ? 1 : 0, Int(b.sourceRGB), Int(b.destinationRGB), Int(b.operationRGB), Int(b.sourceAlpha),
                     Int(b.destinationAlpha), Int(b.operationAlpha), Int(b.writeMask)].map(String.init).joined(separator: ",")
        let attributes = k.attributes.map { "\($0.register):\($0.format):\($0.offset):\($0.buffer)" }.joined(separator: ";")
        let strides = k.strides.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ";")
        let kinds = (k.vertexOptions.vertexAttributes ?? [:]).sorted { $0.key < $1.key }.map { entry -> String in
            let letter: String
            switch entry.value {
            case .float: letter = "f"
            case .unsignedInteger: letter = "u"
            case .signedInteger: letter = "s"
            }
            return "\(entry.key):\(letter)"
        }.joined(separator: ";")
        var fields = ["v1", String(vs, radix: 16), String(ps, radix: 16), k.alphaTest ? "1" : "0", String(k.depthFormat),
                      String(k.stencilFormat), k.colorFormats.map(String.init).joined(separator: ","), blend,
                      attributes.isEmpty ? "-" : attributes, strides.isEmpty ? "-" : strides, kinds.isEmpty ? "-" : kinds]
        if k.sampleCount > 1 { fields.append("s\(k.sampleCount)") }
        return fields.joined(separator: " ")
    }

    private static func parse(_ line: String) -> Record? {
        let f = line.split(separator: " ").map(String.init)
        guard f.count == 11 || f.count == 12, f[0] == "v1", let vs = UInt64(f[1], radix: 16), let ps = UInt64(f[2], radix: 16),
              let depth = UInt(f[4]), let stencil = UInt(f[5]) else { return nil }
        var sampleCount = 1
        if f.count == 12 {
            guard f[11].hasPrefix("s"), let n = Int(f[11].dropFirst()), n > 1 else { return nil }
            sampleCount = n
        }
        let colors = f[6].split(separator: ",").compactMap { UInt($0) }
        let blendValues = f[7].split(separator: ",").compactMap { UInt32($0) }
        guard colors.count == 4, blendValues.count == 8 else { return nil }
        var blend = PipelineKey.Blend()
        blend.enabled = blendValues[0] != 0
        (blend.sourceRGB, blend.destinationRGB, blend.operationRGB) = (blendValues[1], blendValues[2], blendValues[3])
        (blend.sourceAlpha, blend.destinationAlpha, blend.operationAlpha) = (blendValues[4], blendValues[5], blendValues[6])
        blend.writeMask = blendValues[7]
        func pairs(_ text: String) -> [[Int]] {
            text == "-" ? [] : text.split(separator: ";").map { $0.split(separator: ":").compactMap { Int($0) } }
        }
        var attributes: [PipelineKey.Attribute] = []
        for a in pairs(f[8]) {
            guard a.count == 4 else { return nil }
            attributes.append(.init(register: a[0], format: UInt(a[1]), offset: a[2], buffer: a[3]))
        }
        var strides: [Int: Int] = [:]
        for s in pairs(f[9]) {
            guard s.count == 2 else { return nil }
            strides[s[0]] = s[1]
        }
        var kinds: [Int: MSLShaderTranslator.AttributeKind] = [:]
        if f[10] != "-" {
            for entry in f[10].split(separator: ";") {
                let parts = entry.split(separator: ":")
                guard parts.count == 2, let register = Int(parts[0]) else { return nil }
                switch parts[1] {
                case "f": kinds[register] = .float
                case "u": kinds[register] = .unsignedInteger
                case "s": kinds[register] = .signedInteger
                default: return nil
                }
            }
        }
        var options = MSLShaderTranslator.Options()
        options.vertexAttributes = kinds
        let key = PipelineKey(vertexShader: 0, pixelShader: 0, attributes: attributes, vertexOptions: options, strides: strides,
                              colorFormats: colors, depthFormat: depth, stencilFormat: stencil, blend: blend, alphaTest: f[3] == "1",
                              sampleCount: sampleCount)
        return Record(line: line, vertexHash: vs, pixelHash: ps, key: key)
    }
}
