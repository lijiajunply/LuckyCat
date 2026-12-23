import Foundation

/// Coalesces values arriving on arbitrary threads into one main-actor update
/// per interval, so a burst of core callbacks costs a single view refresh.
nonisolated final class UpdateBatcher<Element: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let interval: Duration
    private let limit: Int
    private let deliver: @MainActor @Sendable ([Element]) -> Void
    private var pending: [Element] = []
    private var scheduled = false

    /// `limit` bounds the backlog while the main actor is busy; the oldest
    /// values are dropped first.
    init(
        interval: Duration, limit: Int = .max,
        deliver: @escaping @MainActor @Sendable ([Element]) -> Void
    ) {
        self.interval = interval
        self.limit = max(1, limit)
        self.deliver = deliver
    }

    func append(_ element: Element) {
        let shouldSchedule = lock.withLock {
            pending.append(element)
            // Trim in halves so a sustained burst does not shift on every append.
            if pending.count / 2 >= limit { pending.removeFirst(pending.count - limit) }
            guard !scheduled else { return false }
            scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        Task { @MainActor [self] in
            try? await Task.sleep(for: interval)
            flush()
        }
    }

    /// Delivers whatever is pending without waiting for the interval.
    @MainActor func flush() {
        let values = drain()
        if !values.isEmpty { deliver(values) }
    }

    func discard() {
        _ = drain()
    }

    private func drain() -> [Element] {
        lock.withLock {
            scheduled = false
            defer { pending = [] }
            return pending.count > limit ? Array(pending.suffix(limit)) : pending
        }
    }
}
