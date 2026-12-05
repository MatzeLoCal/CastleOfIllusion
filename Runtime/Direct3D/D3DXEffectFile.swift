import Foundation

/// A compiled Direct3D 9 effect (`fx_2_0`, tag `0xFEFF0901`), as the game hands it to
/// `D3DXCreateEffect`. All 80 effects in data.pak are this format.
///
/// Layout, measured on the 80 files (each parses to its last byte):
/// - `u32 tag`, `u32 size` of the data blob that follows. Every offset in the file is relative to
///   the start of that blob (file offset 8).
/// - The blob holds type descriptions, default values and names (`u32 length` + bytes).
/// - After the blob: `u32 parameters, techniques, unused, objects`, then the parameters, then the
///   techniques with their passes and states.
/// - Then `u32 strings, resources`: strings by object id, and the resources that fill objects:
///   shader bytecode for pass states (usage 0) and the name of the texture a sampler state refers
///   to (usage 1).
struct D3DXEffectFile {
    static let tag: UInt32 = 0xFEFF_0901

    /// `D3DXPARAMETER_TYPE`.
    enum ParameterType: UInt32 {
        case void = 0, bool, int, float, string, texture, texture1D, texture2D, texture3D, textureCube
        case sampler, sampler1D, sampler2D, sampler3D, samplerCube, pixelShader, vertexShader
        case pixelFragment, vertexFragment, unsupported

        var isSampler: Bool { (ParameterType.sampler.rawValue ... ParameterType.samplerCube.rawValue).contains(rawValue) }
        var isTexture: Bool { (ParameterType.texture.rawValue ... ParameterType.textureCube.rawValue).contains(rawValue) }
    }

    /// `D3DXPARAMETER_CLASS`.
    enum ParameterClass: UInt32 {
        case scalar = 0, vector, matrixRows, matrixColumns, object, structure
    }

    /// A type description in the blob: `u32 type, class, name, semantic, elements`, then
    /// `u32 columns, rows` for numeric classes, or `u32 members` and the member types for structs.
    struct TypeInfo {
        var type: ParameterType
        var parameterClass: ParameterClass
        var name: String
        var semantic: String
        var elements: Int
        var columns: Int
        var rows: Int
        var members: [TypeInfo]

        /// Bytes of one element's value in the blob.
        var elementSize: Int {
            switch parameterClass {
            case .scalar, .vector, .matrixRows, .matrixColumns: return 4 * rows * columns
            case .object: return 4
            case .structure: return members.reduce(0) { $0 + $1.totalSize }
            }
        }

        var totalSize: Int { elementSize * max(elements, 1) }
    }

    /// One state assignment in a pass or a sampler: `u32 operation, index, type, value`.
    struct State {
        var operation: UInt32
        var index: UInt32
        var type: TypeInfo
        /// The literal value bytes; for an object type, a u32 object id.
        var value: [UInt8]

        var objectID: UInt32 { value.count >= 4 ? littleEndian(value, 0) : 0 }
        var uintValue: UInt32 { value.count >= 4 ? littleEndian(value, 0) : 0 }
    }

    struct Annotation {
        var type: TypeInfo
        var value: [UInt8]
    }

    struct Parameter {
        var type: TypeInfo
        var flags: UInt32
        var annotations: [Annotation]
        /// Default value bytes. For objects, one u32 object id per element.
        var value: [UInt8]
        /// For samplers: the sampler states of each element.
        var samplerStates: [[State]]

        var name: String { type.name }
    }

    struct Pass {
        var name: String
        var annotations: [Annotation]
        var states: [State]
    }

    struct Technique {
        var name: String
        var annotations: [Annotation]
        var passes: [Pass]
    }

    /// What an object id stands for once the resources are read.
    enum Object {
        case shader([UInt8])
        case string(String)
        /// A sampler's `Texture = <name>` state: the name of the texture parameter.
        case parameterReference(String)
    }

    var parameters: [Parameter] = []
    var techniques: [Technique] = []
    var objectCount = 0
    var objects: [UInt32: Object] = [:]

    init(bytes: [UInt8]) throws {
        let reader = ByteReader(bytes)
        guard try reader.u32(0) == D3DXEffectFile.tag else {
            throw FormatError(String(format: "not an fx_2_0 effect (tag 0x%08X)", try reader.u32(0)))
        }
        let base = 8
        let blobSize = Int(try reader.u32(4))
        try reader.check(base, blobSize, "effect data blob")
        var p = base + blobSize

        func next() throws -> UInt32 {
            let value = try reader.u32(p)
            p += 4
            return value
        }
        func string(_ offset: UInt32) throws -> String {
            if offset == 0 { return "" }
            let at = base + Int(offset)
            let length = Int(try reader.u32(at))
            try reader.check(at + 4, length, "effect string")
            let raw = bytes[(at + 4) ..< (at + 4 + length)]
            let end = raw.firstIndex(of: 0) ?? raw.endIndex
            return String(decoding: raw[raw.startIndex ..< end], as: UTF8.self)
        }
        // Returns the type and the blob offset just after it (struct members follow inline).
        func typeInfo(_ at: Int) throws -> (TypeInfo, Int) {
            guard let type = ParameterType(rawValue: try reader.u32(at)) else {
                throw FormatError("effect type \(try reader.u32(at)) at blob offset \(at - base) is unknown")
            }
            guard let parameterClass = ParameterClass(rawValue: try reader.u32(at + 4)) else {
                throw FormatError("effect class \(try reader.u32(at + 4)) at blob offset \(at - base) is unknown")
            }
            var info = TypeInfo(type: type, parameterClass: parameterClass,
                                name: try string(try reader.u32(at + 8)),
                                semantic: try string(try reader.u32(at + 12)),
                                elements: Int(try reader.u32(at + 16)), columns: 1, rows: 1, members: [])
            var end = at + 20
            switch parameterClass {
            case .scalar, .vector, .matrixRows, .matrixColumns:
                info.columns = Int(try reader.u32(at + 20))
                info.rows = Int(try reader.u32(at + 24))
                end = at + 28
            case .structure:
                let count = Int(try reader.u32(at + 20))
                end = at + 24
                for _ in 0 ..< count {
                    let (member, after) = try typeInfo(end)
                    info.members.append(member)
                    end = after
                }
            case .object:
                break
            }
            return (info, end)
        }
        func value(_ offset: UInt32, _ type: TypeInfo) throws -> [UInt8] {
            let at = base + Int(offset)
            let size = type.totalSize
            try reader.check(at, size, "effect value of \(type.name)")
            return Array(bytes[at ..< at + size])
        }
        func states(at: Int, count: Int) throws -> [State] {
            var result: [State] = []
            for k in 0 ..< count {
                let s = at + 16 * k
                let (type, _) = try typeInfo(base + Int(try reader.u32(s + 8)))
                result.append(State(operation: try reader.u32(s), index: try reader.u32(s + 4), type: type,
                                    value: try value(try reader.u32(s + 12), type)))
            }
            return result
        }
        func annotations(_ count: UInt32) throws -> [Annotation] {
            var result: [Annotation] = []
            for _ in 0 ..< count {
                let (type, _) = try typeInfo(base + Int(try next()))
                result.append(Annotation(type: type, value: try value(try next(), type)))
            }
            return result
        }

        let parameterCount = try next()
        let techniqueCount = try next()
        _ = try next()
        objectCount = Int(try next())

        for _ in 0 ..< parameterCount {
            let (type, _) = try typeInfo(base + Int(try next()))
            let valueOffset = try next()
            let flags = try next()
            let annotationCount = try next()
            var parameter = Parameter(type: type, flags: flags, annotations: try annotations(annotationCount),
                                      value: [], samplerStates: [])
            if type.type.isSampler {
                // Each element: u32 state count, then the states.
                var at = base + Int(valueOffset)
                for _ in 0 ..< max(type.elements, 1) {
                    let count = Int(try reader.u32(at))
                    parameter.samplerStates.append(try states(at: at + 4, count: count))
                    at += 4 + 16 * count
                }
            } else {
                parameter.value = try value(valueOffset, type)
            }
            parameters.append(parameter)
        }

        for _ in 0 ..< techniqueCount {
            let name = try string(try next())
            let annotationCount = try next()
            let passCount = try next()
            var technique = Technique(name: name, annotations: try annotations(annotationCount), passes: [])
            for _ in 0 ..< passCount {
                let passName = try string(try next())
                let passAnnotations = try next()
                let stateCount = Int(try next())
                let passAnnotationList = try annotations(passAnnotations)
                let passStates = try states(at: p, count: stateCount)
                p += 16 * stateCount
                technique.passes.append(Pass(name: passName, annotations: passAnnotationList, states: passStates))
            }
            techniques.append(technique)
        }

        let stringCount = try next()
        let resourceCount = try next()
        for _ in 0 ..< stringCount {
            let id = try next()
            let size = Int(try next())
            try reader.check(p, size, "effect string object")
            let raw = bytes[p ..< p + size]
            let end = raw.firstIndex(of: 0) ?? raw.endIndex
            objects[id] = .string(String(decoding: raw[raw.startIndex ..< end], as: UTF8.self))
            p += (size + 3) & ~3
        }
        for _ in 0 ..< resourceCount {
            let technique = try next()
            let index = Int(try next())
            let element = Int(try next())
            let stateIndex = Int(try next())
            let usage = try next()
            let size = Int(try next())
            try reader.check(p, size, "effect resource")
            let data = Array(bytes[p ..< p + size])
            p += (size + 3) & ~3

            // Find the state this resource fills.
            let state: State
            if technique == 0xFFFF_FFFF {
                guard index < parameters.count, element < parameters[index].samplerStates.count,
                      stateIndex < parameters[index].samplerStates[element].count else {
                    throw FormatError("effect resource for parameter \(index) element \(element) state \(stateIndex) has no state")
                }
                state = parameters[index].samplerStates[element][stateIndex]
            } else {
                guard Int(technique) < techniques.count, index < techniques[Int(technique)].passes.count,
                      stateIndex < techniques[Int(technique)].passes[index].states.count else {
                    throw FormatError("effect resource for technique \(technique) pass \(index) state \(stateIndex) has no state")
                }
                state = techniques[Int(technique)].passes[index].states[stateIndex]
            }
            switch usage {
            case 0:
                objects[state.objectID] = .shader(data)
            case 1:
                let end = data.firstIndex(of: 0) ?? data.endIndex
                objects[state.objectID] = .parameterReference(String(decoding: data[..<end], as: UTF8.self))
            default:
                throw FormatError("effect resource usage \(usage) (an expression) is not supported")
            }
        }
        guard p == bytes.count else {
            throw FormatError("effect has \(bytes.count - p) bytes after its resources")
        }
    }

    func parameterIndex(named name: String) -> Int? {
        parameters.firstIndex { $0.name == name }
    }
}

@inline(__always)
func littleEndian(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
    UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8 | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
}

/// The effect state operations the game's effects use (index into D3DX's state table).
///
/// Only operations seen in the 80 effects are listed, and each was checked against its values:
/// fill mode 2–3, blend factors 1/2/3/5/6, cull 1–3, compare 4/5/7, alpha ref 128, blend op 1,
/// a float depth bias, shader objects of type 15/16, texture objects, address 1–3, filters 0–2.
/// 2, 5 and 12 sit between measured neighbours. Anything else is reported by the runtime.
enum D3DXEffectStateOperation: UInt32 {
    case zEnable = 0, fillMode = 1, shadeMode = 2, zWriteEnable = 3, alphaTestEnable = 4, lastPixel = 5
    case srcBlend = 6, destBlend = 7, cullMode = 8, zFunc = 9, alphaRef = 10, alphaFunc = 11
    case ditherEnable = 12, alphaBlendEnable = 13
    case blendOp = 75
    case depthBias = 98
    case vertexShader = 146, pixelShader = 147
    case texture = 164, addressU = 165, addressV = 166
    case magFilter = 169, minFilter = 170, mipFilter = 171

    /// The D3DRENDERSTATETYPE a render-state operation sets, or nil for other kinds.
    var renderState: UInt32? {
        switch self {
        case .zEnable: return 7
        case .fillMode: return 8
        case .shadeMode: return 9
        case .zWriteEnable: return 14
        case .alphaTestEnable: return 15
        case .lastPixel: return 16
        case .srcBlend: return 19
        case .destBlend: return 20
        case .cullMode: return 22
        case .zFunc: return 23
        case .alphaRef: return 24
        case .alphaFunc: return 25
        case .ditherEnable: return 26
        case .alphaBlendEnable: return 27
        case .blendOp: return 171
        case .depthBias: return 195
        default: return nil
        }
    }

    /// The D3DSAMPLERSTATETYPE a sampler operation sets, or nil.
    var samplerState: UInt32? {
        switch self {
        case .addressU: return 1
        case .addressV: return 2
        case .magFilter: return 5
        case .minFilter: return 6
        case .mipFilter: return 7
        default: return nil
        }
    }
}
