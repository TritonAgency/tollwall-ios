import Foundation

/// Analytics events waiting to be sent. Bounded and persisted: when the device stays offline the
/// oldest events are dropped, by count (`maxSize`) and by age (`maxAge`).
final class EventQueue: @unchecked Sendable {
    struct Entry: Equatable {
        let id: Int
        let userId: String
        let queuedAt: Double // seconds since 1970
        let event: JSON
    }

    struct Batch {
        let userId: String
        let entries: [Entry]
    }

    private static let file = "events.json"
    private let store: KeyValueStore
    private let clock: @Sendable () -> Date
    private let maxSize: Int
    private let maxAge: TimeInterval
    private let lock = NSLock()
    private var loaded = false
    private var entries: [Entry] = []
    private var nextId = 0

    init(store: KeyValueStore, clock: @escaping @Sendable () -> Date, maxSize: Int = 200, maxAge: TimeInterval = 7 * 24 * 60 * 60) {
        self.store = store
        self.clock = clock
        self.maxSize = maxSize
        self.maxAge = maxAge
    }

    func add(userId: String, event: JSON) {
        lock.locked {
            load()
            entries.append(Entry(id: nextId, userId: userId, queuedAt: clock().timeIntervalSince1970, event: event))
            nextId += 1
            if entries.count > maxSize { entries.removeFirst(entries.count - maxSize) }
            persist()
        }
    }

    var count: Int { lock.locked { load(); return entries.count } }

    /// The oldest events of one customer: at most `max` (the API takes 50 per call) and at most
    /// about `maxBytes` of JSON (the API takes 128 kB per call).
    func peek(max: Int = 50, maxBytes: Int = 100_000) -> Batch? {
        lock.locked {
            load()
            guard let first = entries.first else { return nil }
            var picked: [Entry] = []
            var bytes = 0
            for entry in entries {
                if entry.userId != first.userId || picked.count >= max { break }
                bytes += entry.event.stringify().utf8.count + 1
                if !picked.isEmpty, bytes > maxBytes { break }
                picked.append(entry)
            }
            return Batch(userId: first.userId, entries: picked)
        }
    }

    func remove(_ batch: Batch) {
        lock.locked {
            load()
            let gone = Set(batch.entries.map(\.id))
            entries.removeAll { gone.contains($0.id) }
            persist()
        }
    }

    /// Drops events that are too old to be worth sending.
    func prune() {
        lock.locked {
            load()
            let cutoff = clock().timeIntervalSince1970 - maxAge
            let before = entries.count
            entries.removeAll { $0.queuedAt < cutoff }
            if entries.count != before { persist() }
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let saved = JSON.parseObject(store.read(EventQueue.file)) else { return }
        for item in saved.list("events") {
            guard let user = item.string("user"), let event = item["event"], event.objectValue != nil else { continue }
            entries.append(Entry(id: nextId, userId: user, queuedAt: item["queued_at"]?.doubleValue ?? 0, event: event))
            nextId += 1
        }
        if entries.count > maxSize { entries.removeFirst(entries.count - maxSize) }
    }

    private func persist() {
        let list: [JSON] = entries.map { .object(["user": .string($0.userId), "queued_at": .number($0.queuedAt), "event": $0.event]) }
        store.write(EventQueue.file, JSON.object(["events": .array(list)]).stringify())
    }
}
