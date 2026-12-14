import Foundation

/// The app's event listeners (`Tollwall.onEvent`). Listeners are added and removed from any
/// thread; `emit` runs on the main thread.
final class EventHub: @unchecked Sendable {
    typealias Listener = (TollwallEvent) -> Void

    private let lock = NSLock()
    private var listeners: [(id: Int, listener: Listener)] = []
    private var nextId = 0

    var isEmpty: Bool { lock.locked { listeners.isEmpty } }

    func add(_ listener: @escaping Listener) -> TollwallEventSubscription {
        let id: Int = lock.locked {
            nextId += 1
            listeners.append((nextId, listener))
            return nextId
        }
        return TollwallEventSubscription { [weak self] in
            guard let self else { return }
            self.lock.locked { self.listeners.removeAll { $0.id == id } }
        }
    }

    /// Calls every listener in the order they were added. A listener added or removed meanwhile
    /// takes effect from the next event.
    func emit(_ event: TollwallEvent) {
        let targets = lock.locked { listeners.map(\.listener) }
        for listener in targets { listener(event) }
    }
}
