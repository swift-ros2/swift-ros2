import Foundation

/// A property that one thread reads while another writes it, for what a mock records: the code
/// under test records from its own threads while the test polls.
///
/// A change in place, such as `append`, holds the lock from its read to its write.
@propertyWrapper
public final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()

    public init(wrappedValue: Value) {
        self.value = wrappedValue
    }

    public var wrappedValue: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        _modify {
            lock.lock()
            defer { lock.unlock() }
            yield &value
        }
    }
}
