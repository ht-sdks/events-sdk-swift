import Foundation

#if canImport(CoreData) && (os(iOS) || os(macOS) || targetEnvironment(macCatalyst))

/// Message ids the host consumed, kept until a sync stops returning them. The server returns a
/// consumed message until it processes the event, which the analytics queue may not have sent yet,
/// so without this a sync in that window re-inserts the row. Unlike `MessageDismissalLog`, an entry
/// is forgotten once the server drops the id, so a later send can deliver the message again.
struct MessageConsumptionLog {

    static let defaultsKey = "com.hightouch.messages.consumed"

    /// Bounds an entry the server never clears, e.g. if the event is lost. Long enough to outlast an
    /// event queued while offline.
    static let maxAge: TimeInterval = 24 * 60 * 60

    /// Static because callers create a fresh instance per use.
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

    /// Returns `false`, recording nothing, if `messageId` is already pending, so a repeat call can
    /// be told apart atomically.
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

    /// Forgets ids absent from `returnedIds`. Only call it with a complete server response.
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

    /// Drops entries past `maxAge` before running `body`.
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
