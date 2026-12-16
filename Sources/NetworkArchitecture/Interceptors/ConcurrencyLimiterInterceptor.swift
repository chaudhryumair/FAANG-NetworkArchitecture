import Foundation

/// Client-side concurrency limiter (token-bucket / semaphore style).
///
/// Limits the number of concurrent in-flight requests per host (or globally).
/// Prevents thundering herds and protects both the device and backend under
/// high load — a standard production pattern at FAANG scale.
///
/// Place early in the interceptor chain (after Metrics, before CircuitBreaker).
public actor ConcurrencyLimiterInterceptor: Interceptor {

    public struct Policy: Sendable {
        /// Maximum concurrent requests per host. `nil` means unlimited for that host.
        public var maxConcurrentPerHost: Int
        /// Global maximum concurrent requests across all hosts.
        public var maxConcurrentGlobal: Int?
        /// How long a waiter will wait for a slot before failing.
        public var acquireTimeout: TimeInterval

        public init(
            maxConcurrentPerHost: Int = 6,
            maxConcurrentGlobal: Int? = 32,
            acquireTimeout: TimeInterval = 30
        ) {
            self.maxConcurrentPerHost = max(1, maxConcurrentPerHost)
            self.maxConcurrentGlobal = maxConcurrentGlobal.map { max(1, $0) }
            self.acquireTimeout = acquireTimeout
        }
    }

    private let policy: Policy

    private var hostInFlight: [String: Int] = [:]
    private var globalInFlight: Int = 0

    /// Continuations waiting for a slot (host → list of waiters).
    private var hostWaiters: [String: [CheckedContinuation<Void, Error>]] = [:]
    private var globalWaiters: [CheckedContinuation<Void, Error>] = []

    public init(policy: Policy = Policy()) {
        self.policy = policy
    }

    // Convenience
    public init(maxConcurrentPerHost: Int = 6, maxConcurrentGlobal: Int? = 32) {
        self.policy = Policy(
            maxConcurrentPerHost: maxConcurrentPerHost,
            maxConcurrentGlobal: maxConcurrentGlobal
        )
    }

    nonisolated public func prepare(_ context: RequestContext) async throws {
        try await self._prepare(context)
    }

    nonisolated public func process(_ context: RequestContext) async throws {
        await self._process(context)
    }

    // MARK: - Private

    private func _prepare(_ context: RequestContext) async throws {
        let host = context.request.url?.host ?? "_global_"

        // Fast path – slot available
        if canAcquire(host: host) {
            acquire(host: host)
            context.metadata["concurrencySlotAcquired"] = true
            context.metadata["concurrencyHost"] = host
            return
        }

        // Slow path – wait with timeout
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await self.waitForSlot(host: host)
            }

            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(self.policy.acquireTimeout * 1_000_000_000))
                throw NetworkError.timeout
            }

            // First finished wins
            try await group.next()
            group.cancelAll()
        }

        acquire(host: host)
        context.metadata["concurrencySlotAcquired"] = true
        context.metadata["concurrencyHost"] = host
    }

    private func _process(_ context: RequestContext) async {
        guard context.metadata["concurrencySlotAcquired"] as? Bool == true,
              let host = context.metadata["concurrencyHost"] as? String else {
            return
        }
        release(host: host)
    }

    private func canAcquire(host: String) -> Bool {
        let hostCount = hostInFlight[host] ?? 0
        if hostCount >= policy.maxConcurrentPerHost {
            return false
        }
        if let globalMax = policy.maxConcurrentGlobal, globalInFlight >= globalMax {
            return false
        }
        return true
    }

    private func acquire(host: String) {
        hostInFlight[host, default: 0] += 1
        globalInFlight += 1
    }

    private func release(host: String) {
        let current = hostInFlight[host] ?? 1
        hostInFlight[host] = max(0, current - 1)
        globalInFlight = max(0, globalInFlight - 1)

        // Wake one waiter for this host if any
        if var waiters = hostWaiters[host], !waiters.isEmpty {
            let waiter = waiters.removeFirst()
            hostWaiters[host] = waiters
            waiter.resume()
            return
        }

        // Otherwise wake a global waiter
        if !globalWaiters.isEmpty {
            let waiter = globalWaiters.removeFirst()
            waiter.resume()
        }
    }

    private func waitForSlot(host: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            hostWaiters[host, default: []].append(continuation)
        }
    }
}
