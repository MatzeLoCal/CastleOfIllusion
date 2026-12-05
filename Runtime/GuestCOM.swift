import Foundation

/// Builds guest vtables for COM interfaces whose implementation is native: the slot order is copied
/// from the corresponding IndirectX class in the binary (Feral's own layout, which the game was
/// compiled against: two destructor slots, then AddRef, Release, QueryInterface, then the
/// interface's methods), and every slot is bound by its method name to a native handler.
extension GuestRuntime {
    /// A run of vtable slots between two offset-to-top / typeinfo headers.
    struct VTableGroup {
        let start: UInt32
        let methods: [(address: UInt32, name: String)]
        /// A secondary group: the vtable of a base-class subobject (entries are this-adjusting thunks).
        let isSecondary: Bool
    }

    func vtableGroups(symbol: String) -> [VTableGroup] {
        guard let base = file.symbols.first(where: { $0.name == symbol && $0.isDefinedInSection })?.value else { return [] }
        let starts = Set(functions.functions.map(\.address))
        var groups: [VTableGroup] = []
        var cursor = base
        let classTypeinfo = memory.read32(base + 4)
        while groups.count < 16 {
            // header: offset-to-top, typeinfo; then methods. Every group of one class carries the
            // class's typeinfo, which also stops the walk at the next class's vtable.
            let typeinfo = memory.read32(cursor + 4)
            guard typeinfo != 0, typeinfo == classTypeinfo else { break }
            var methods: [(UInt32, String)] = []
            var slot = cursor + 8
            while methods.count < 512 {
                let entry = memory.read32(slot)
                guard starts.contains(entry) else { break }
                var name = describe(entry).components(separatedBy: " +").first ?? "?"
                if name.hasPrefix("non-virtual thunk to ") { name = String(name.dropFirst("non-virtual thunk to ".count)) }
                methods.append((entry, name))
                slot += 4
            }
            if methods.isEmpty { break }
            groups.append(VTableGroup(start: cursor + 8, methods: methods, isSecondary: !groups.isEmpty))
            cursor = slot
        }
        return groups
    }

    /// The group the interface pointer uses. The game holds a pointer to the COM interface subobject,
    /// so a secondary group that starts like Feral's IUnknown wins (the longest of them); the primary
    /// group can carry IndirectX's internal virtuals (IdxDirect3DSwapChain9 has CreateBackBuffer()
    /// before Present) and is used only when the interface is the primary base.
    func interfaceGroup(symbol: String) -> VTableGroup? {
        let candidates = vtableGroups(symbol: symbol).filter { g in
            g.methods.count >= 5 && g.methods[2].name.contains("::AddRef(") && g.methods[3].name.contains("::Release(")
                && g.methods[4].name.contains("::QueryInterface(")
        }
        if let secondary = candidates.filter(\.isSecondary).max(by: { $0.methods.count < $1.methods.count }) { return secondary }
        return candidates.first
    }

    /// Builds a guest vtable for `className` (an IndirectX class) whose slots call native handlers
    /// found by `handler(name)` (or `fallback`); `user` is passed to every slot. Returns the vtable
    /// address an object's vptr must hold, or 0 if the class is not in the binary.
    func buildNativeVTable(className: String, user: UInt32, handler: (String) -> coi_fn?, fallback: coi_fn) -> (vptr: UInt32, bound: Int, stubbed: Int) {
        let symbol = "__ZTVN9IndirectX\(className.count)\(className)E"
        guard let group = interfaceGroup(symbol: symbol) else {
            coi_log_text("COM: no interface vtable for \(className)")
            return (0, 0, 0)
        }
        let table = coi_calloc(1, 8 + UInt32(group.methods.count) * 4)
        var bound = 0, stubbed = 0
        for (slot, method) in group.methods.enumerated() {
            let fn: coi_fn
            if let h = handler(method.name) { fn = h; bound += 1 } else { fn = fallback; stubbed += 1 }
            let thunk = method.name.withCString { coi_register_native(fn, $0, user) }
            memory.write32(table + 8 + UInt32(slot) * 4, thunk)
        }
        return (table + 8, bound, stubbed)
    }

    /// Builds a guest vtable from the first slot group of any C++ class's vtable symbol.
    func buildNativeVTable(symbol: String, user: UInt32, handler: (String) -> coi_fn?, fallback: coi_fn) -> UInt32 {
        guard let group = vtableGroups(symbol: symbol).first else {
            coi_log_text("vtable \(symbol) not found")
            return 0
        }
        let table = coi_calloc(1, 8 + UInt32(group.methods.count) * 4)
        for (slot, method) in group.methods.enumerated() {
            let fn = handler(method.name) ?? fallback
            memory.write32(table + 8 + UInt32(slot) * 4, method.name.withCString { coi_register_native(fn, $0, user) })
        }
        return table + 8
    }

    /// The stand-in for Feral's application object (CMacGame / CCastleOfIllusionGame), which the
    /// game asks for display options and window state. Its vtable copies CCastleOfIllusionGame's.
    func buildFeralGameObject() {
        let vptr = buildNativeVTable(symbol: "__ZTV21CCastleOfIllusionGame", user: 0,
                                     handler: { name in name.withCString { coi_feral_handler($0) } }, fallback: coi_feral_stub)
        let object = coi_calloc(1, 0x2000)
        memory.write32(object, vptr)
        coi_set_mac_game(object)
        coi_set_feral_helpers(address(ofSymbol: "__ZN7CStringC1EPKcl") ?? 0, address(ofSymbol: "__ZNK7CString7GetUTF8Ev") ?? 0,
                              address(ofSymbol: "__ZN5NData7SetDataEiPKvb") ?? 0)
        coi_set_cstring_destructor(address(ofSymbol: "__ZN7CStringD1Ev") ?? 0)
    }

    /// The Direct3D 9, D3DX and DirectInput 8 classes the port implements natively: Direct3D and
    /// D3DX in Swift (`D3D9Bindings`), DirectInput in C (`coi_dinput.c`).
    func buildDirect3DClasses() {
        var bound = 0, stubbed = 0
        for kind in D3DKind.allCases {
            let result = buildNativeVTable(className: kind.className, user: kind.rawValue,
                                           handler: { D3D9Bindings.handler(kind: kind, method: $0) }, fallback: coi_com_stub)
            D3DRegistry.vtables[Int(kind.rawValue)] = result.vptr
            bound += result.bound
            stubbed += result.stubbed
        }
        let count = coi_com_class_count()
        for kind in 0 ..< count {
            guard let cName = coi_com_class_name(kind) else { continue }
            let name = String(cString: cName)
            let result = buildNativeVTable(className: name, user: kind, handler: { method in method.withCString { coi_com_handler(kind, $0) } },
                                           fallback: coi_com_stub)
            coi_com_set_vtable(kind, result.vptr)
            bound += result.bound
            stubbed += result.stubbed
        }
        coi_log_text("Direct3D/DirectInput: \(D3DKind.allCases.count + Int(count)) classes, \(bound) methods implemented, \(stubbed) answering S_OK")
    }
}
