import Foundation

/// Token provider closure. Must be Sendable and async-safe.
public typealias TokenProvider = @Sendable () async throws -> String?

/// Controls how many times the token refresh is attempted when it fails.
///
/// - `none`: Fail immediately and propagate the error to all waiting requests (default).
/// - `once`: Retry the refresh exactly once before failing all waiters.
public enum RefreshRetryPolicy: Sendable {
    case none
    case once
}

/// Production Auth interceptor with single-flight refresh support.
/// Prevents thundering-herd of simultaneous refresh calls.
///
/// On successful refresh the interceptor sets `context.authRefreshed = true`.
/// `NetworkClient` then transparently re-executes the original request once
/// with the new token.
public actor AuthInterceptor: Interceptor {

    private let tokenProvider: TokenProvider
    private let refreshHandler: (@Sendable () async throws -> String)?
    private let refreshRetryPolicy: RefreshRetryPolicy

    /// In-flight refresh task shared by all concurrent 401s.
    private var refreshTask: Task<String, Error>?

    public init(
        tokenProvider: @escaping TokenProvider,
        refreshHandler: (@Sendable () async throws -> String)? = nil,
        refreshRetryPolicy: RefreshRetryPolicy = .none
    ) {
        self.tokenProvider = tokenProvider
        self.refreshHandler = refreshHandler
        self.refreshRetryPolicy = refreshRetryPolicy
    }

    nonisolated public func prepare(_ context: RequestContext) async throws {
        try await self._prepare(context)
    }

    nonisolated public func process(_ context: RequestContext) async throws {
        try await self._process(context)
    }

    private func _prepare(_ context: RequestContext) async throws {
        if let token = try await tokenProvider() {
            context.request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
    }

    private func _process(_ context: RequestContext) async throws {
        guard context.statusCode == 401,
              let refreshHandler else {
            return
        }

        // Single-flight refresh
        let token: String
        if let existing = refreshTask {
            token = try await existing.value
        } else {
            let task = Task {
                try await self.performRefresh(using: refreshHandler)
            }
            refreshTask = task
            defer { refreshTask = nil }

            do {
                token = try await task.value
            } catch {
                // Propagate failure to all waiters; do not mark authRefreshed
                throw error
            }
        }

        // Update the request so the client can re-execute with the fresh token
        context.request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        context.authRefreshed = true
    }

    /// Executes the refresh handler according to the configured retry policy.
    private func performRefresh(
        using handler: @Sendable () async throws -> String
    ) async throws -> String {
        do {
            return try await handler()
        } catch {
            guard refreshRetryPolicy == .once else {
                throw error
            }
            // One additional attempt
            return try await handler()
        }
    }
}
