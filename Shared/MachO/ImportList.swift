import Foundation

/// The imported symbols of the original binary, in the order that defines their thunk numbers.
///
/// The runtime loader and the recompiler both use this one definition: import i gets the guest
/// address COI_IMPORT_THUNK_BASE + 16·i, and the generated import table lists the same order.
struct ImportList {
    struct Entry {
        let index: Int
        let symbolName: String
        let library: String
    }

    let entries: [Entry]
    private let indexByKey: [String: Int]

    init(file: MachOFile) {
        var entries: [Entry] = []
        var indexByKey: [String: Int] = [:]
        for binding in file.bindings where binding.kind != .weak {
            let key = Self.key(library: binding.library, symbol: binding.symbolName)
            if indexByKey[key] == nil {
                indexByKey[key] = entries.count
                entries.append(Entry(index: entries.count, symbolName: binding.symbolName, library: binding.library))
            }
        }
        self.entries = entries
        self.indexByKey = indexByKey
    }

    static func key(library: String, symbol: String) -> String { library + "\u{0}" + symbol }

    func index(library: String, symbol: String) -> Int? { indexByKey[Self.key(library: library, symbol: symbol)] }

    /// Thunk address for import `index`.
    static func thunkAddress(_ index: Int) -> UInt32 { 0xFFF0_0000 &+ UInt32(index) &* 16 }
}
