import Foundation

/// The test host is the real app, so `UserDefaults.standard` holds the
/// developer's own settings and is shared by tests running in parallel.
/// Values stay in memory: a temporary suite would leave a plist behind.
nonisolated final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // Never written to; anything not overridden below cannot reach the app.
        super.init(suiteName: "com.luckyfish.LuckyClashTests.unused")!
    }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func integer(forKey key: String) -> Int { (object(forKey: key) as? NSNumber)?.intValue ?? 0 }
    override func bool(forKey key: String) -> Bool { (object(forKey: key) as? NSNumber)?.boolValue ?? false }

    override func set(_ value: Any?, forKey key: String) { lock.withLock { values[key] = value } }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func removeObject(forKey key: String) { lock.withLock { values[key] = nil } }
}
