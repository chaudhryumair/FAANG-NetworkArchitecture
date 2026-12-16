import Foundation

/// Token provider closure. Must be Sendable and async-safe.
public typealias TokenProvider = @Sendable () async throws -> String?

/// Controls how many times the token refresh is attempted when it fails.
public enum RefreshRetryPolicy: Sendable {
    case none
    case once
}

/// Production Auth interceptor with single-flight refresh support.
///
/// Authorization header format is controlled by `AuthScheme`
/// (Bearer / Token / raw / custom) so the library stays generic.
public actor AuthInterceptor: Interceptor {

    private let tokenProvider: TokenProvider
    private let refreshHandler: (@Sendable () async throws -> String)?
    private let refreshRetryPolicy: RefreshRetryPolicy
    private let authScheme: AuthScheme

    private var refreshTask: Task<String, Error>?

    public init(
        tokenProvider: @escaping TokenProvider,
        refreshHandler: (@Sendable () async throws -> String)? = nil,
        refreshRetryPolicy: RefreshRetryPolicy = .none,
        authScheme: AuthScheme = .bearer
    ) {
        self.tokenProvider = tokenProvider
        self.refreshHandler = refreshHandler
        self.refreshRetryPolicy = refreshRetryPolicy
        self.authScheme = authScheme
    }

    nonisolated public func prepare(_ context: RequestContext) async throws {
        try await self._prepare(context)
    }

    nonisolated public func process(_ context: RequestContext) async throws {
        try await self._process(context)
    }

    private func _prepare(_ context: RequestContext) async throws {
        // Respect endpoints that explicitly opt out of authentication
        if let requiresAuth = context.metadata["requiresAuthentication"] as? Bool,
           requiresAuth == false {
            return
        }

        if let token = try await tokenProvider() {
            let value = authScheme.value(for: token)
            context.request.setValue(value, forHTTPHeaderField: "Authorization")
        }
    }

    private func _process(_ context: RequestContext) async throws {
        guard context.statusCode == 401,
              let refreshHandler else {
            return
        }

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
                throw error
            }
        }

        let value = authScheme.value(for: token)
        context.request.setValue(value, forHTTPHeaderField: "Authorization")
        context.authRefreshed = true
    }

    private func performRefresh(
        using handler: @Sendable () async throws -> String
    ) async throws -> String {
        do {
            return try await handler()
        } catch {
            guard refreshRetryPolicy == .once else { throw error }
            return try await handler()
        }
    }
}
