/// Carries a value the compiler can't prove thread-safe across a queue hop
/// that is safe by construction: an immutable pixel buffer handed to the one
/// queue that writes it, or a layer used only from the render queue. One
/// named place for the promise instead of scattered annotations.
struct Unchecked<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
