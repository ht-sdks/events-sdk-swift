import Foundation

#if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))

struct MessageConsumptionLog {

    static let defaultsKey = "com.hightouch.messages.consumed"

    static let maxAge: TimeInterval = 24 * 60 * 60

    private static let lock = NSLock()

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func pendingIds(owner: MessageOwner, now: Date = Date()) -> Set<String> {
        MessageConsumptionLog.lock.lock()
        defer { MessageConsumptionLog.lock.unlock() }
        let entries = load()[owner.storageKey] ?? [:]
        return Set(entries.filter { MessageConsumptionLog.isLive($0.value, now: now) }.keys)
    }

    @discardableResult
    func record(messageId: String, owner: MessageOwner, now: Date = Date()) -> Bool {
        var recorded = false
        update(owner, now: now) { entries in
            guard entries[messageId] == nil else { return }
            entries[messageId] = now.timeIntervalSince1970
            recorded = true
        }
        return recorded
    }

    func prune(owner: MessageOwner, returnedIds: Set<String>, now: Date = Date()) {
        update(owner, now: now) { entries in
            entries = entries.filter { returnedIds.contains($0.key) }
        }
    }

    func clear(owner: MessageOwner? = nil) {
        MessageConsumptionLog.lock.lock()
        defer { MessageConsumptionLog.lock.unlock() }
        guard let owner = owner else {
            defaults.removeObject(forKey: MessageConsumptionLog.defaultsKey)
            return
        }
        var all = load()
        guard all[owner.storageKey] != nil else { return }
        all[owner.storageKey] = nil
        defaults.set(all, forKey: MessageConsumptionLog.defaultsKey)
    }

    private static func isLive(_ consumedAt: TimeInterval, now: Date) -> Bool {
        now.timeIntervalSince1970 - consumedAt < maxAge
    }

    private func load() -> [String: [String: TimeInterval]] {
        (defaults.dictionary(forKey: MessageConsumptionLog.defaultsKey) as? [String: [String: TimeInterval]]) ?? [:]
    }

    private func update(_ owner: MessageOwner, now: Date, _ body: (inout [String: TimeInterval]) -> Void) {
        MessageConsumptionLog.lock.lock()
        defer { MessageConsumptionLog.lock.unlock() }
        var all = load()
        var entries = (all[owner.storageKey] ?? [:]).filter { MessageConsumptionLog.isLive($0.value, now: now) }
        body(&entries)
        all[owner.storageKey] = entries.isEmpty ? nil : entries
        defaults.set(all, forKey: MessageConsumptionLog.defaultsKey)
    }
}
#endif
