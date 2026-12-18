// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// VERIFICATION ONLY: compiled into the throwaway binaries that typecheck.sh and
// build-catalyst.sh build, never into the app that Xcode builds.
// Recent SwiftUI SDKs declare @State as a macro whose plugin ships only with
// Xcode. This shim lets `scripts/typecheck.sh` and `scripts/build-catalyst.sh`
// check and build the app with the Command Line Tools alone. It is applied to a
// temporary copy where "@State" is renamed "@TCState".

import SwiftUI

@propertyWrapper
struct TCState<Value>: DynamicProperty {
    private let box: Box
    final class Box: @unchecked Sendable { var value: Value; init(_ v: Value) { value = v } }
    init(wrappedValue: Value) { box = Box(wrappedValue) }
    init(initialValue: Value) { box = Box(initialValue) }
    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }
    var projectedValue: Binding<Value> {
        let b = box
        return Binding(get: { b.value }, set: { b.value = $0 })
    }
}

extension TCState where Value: ExpressibleByNilLiteral {
    init() { self.init(wrappedValue: nil) }
}
