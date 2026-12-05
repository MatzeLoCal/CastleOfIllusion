import Foundation

/// A parse failure in one of the original game files. The message names the field that was wrong.
struct FormatError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Bounds-checked little-endian reads from an in-memory file.
///
/// Every field of the original i386 binary is read through this type, so a truncated or foreign file
/// fails with a message instead of reading past the end.
struct ByteReader {
    let bytes: [UInt8]

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    var count: Int { bytes.count }

    func check(_ offset: Int, _ length: Int, _ what: @autoclosure () -> String) throws {
        guard offset >= 0, length >= 0, offset <= bytes.count - length else {
            throw FormatError("\(what()) lies outside the file (offset \(offset), length \(length), file \(bytes.count))")
        }
    }

    func u8(_ offset: Int) throws -> UInt8 {
        try check(offset, 1, "byte")
        return bytes[offset]
    }

    func u16(_ offset: Int) throws -> UInt16 {
        try check(offset, 2, "u16")
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    func u32(_ offset: Int) throws -> UInt32 {
        try check(offset, 4, "u32")
        return UInt32(bytes[offset])
            | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16
            | UInt32(bytes[offset + 3]) << 24
    }

    func u64(_ offset: Int) throws -> UInt64 {
        UInt64(try u32(offset)) | UInt64(try u32(offset + 4)) << 32
    }

    /// A NUL-padded fixed-width name such as a segment or section name.
    func fixedString(_ offset: Int, length: Int) throws -> String {
        try check(offset, length, "fixed string")
        let slice = bytes[offset ..< offset + length]
        let end = slice.firstIndex(of: 0) ?? slice.endIndex
        return String(decoding: bytes[offset ..< end], as: UTF8.self)
    }

    /// A NUL-terminated string starting at `offset`.
    func cString(_ offset: Int) throws -> String {
        try check(offset, 1, "string")
        var end = offset
        while end < bytes.count, bytes[end] != 0 { end += 1 }
        guard end < bytes.count else { throw FormatError("unterminated string at offset \(offset)") }
        return String(decoding: bytes[offset ..< end], as: UTF8.self)
    }
}

/// A forward cursor over a byte range, for the variable-length dyld opcode streams.
struct ByteCursor {
    let bytes: [UInt8]
    private(set) var position: Int
    let end: Int

    init(bytes: [UInt8], start: Int, end: Int) {
        self.bytes = bytes
        self.position = start
        self.end = end
    }

    var atEnd: Bool { position >= end }

    mutating func u8() throws -> UInt8 {
        guard position < end else { throw FormatError("opcode stream ended early at offset \(position)") }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func uleb128() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let byte = try u8()
            guard shift < 64 else { throw FormatError("ULEB128 too long at offset \(position)") }
            result |= UInt64(byte & 0x7F) << shift
            shift += 7
            if byte & 0x80 == 0 { return result }
        }
    }

    mutating func sleb128() throws -> Int64 {
        var result: Int64 = 0
        var shift: Int64 = 0
        var byte: UInt8 = 0
        repeat {
            byte = try u8()
            guard shift < 64 else { throw FormatError("SLEB128 too long at offset \(position)") }
            result |= Int64(byte & 0x7F) << shift
            shift += 7
        } while byte & 0x80 != 0
        if shift < 64, byte & 0x40 != 0 { result |= -(Int64(1) << shift) }
        return result
    }

    mutating func cString() throws -> String {
        let start = position
        while position < end, bytes[position] != 0 { position += 1 }
        guard position < end else { throw FormatError("unterminated string in opcode stream at offset \(start)") }
        defer { position += 1 }
        return String(decoding: bytes[start ..< position], as: UTF8.self)
    }
}
