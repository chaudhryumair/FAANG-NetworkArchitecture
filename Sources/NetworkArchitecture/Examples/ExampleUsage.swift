import Foundation

#if DEBUG

// MARK: - Example Models

public struct User: Codable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let email: String
}

public struct CreateUserRequest: Codable, Sendable {
    public let name: String
    public let email: String
}

public struct Payment: Codable, Sendable {
    public let id: String
    public let amount: Decimal
    public let status: String
}

// MARK: - Example Endpoints (version-agnostic paths)

public struct GetUserEndpoint: Endpoint {
    public typealias Response = User
    public let id: String

    public init(id: String) { self.id = id }

    public var path: String { "users/\(id)" }   // ← no /v1
    public var method: HTTPMethod { .get }
}

public struct ListUsersEndpoint: Endpoint {
    public typealias Response = [User]

    public var path: String { "users" }         // ← no /v1
    public var method: HTTPMethod { .get }
    public var queryItems: [URLQueryItem]? {
        [URLQueryItem(name: "limit", value: "50")]
    }
}

public struct CreateUserEndpoint: Endpoint {
    public typealias Response = User
    public let payload: CreateUserRequest

    public init(name: String, email: String) {
        self.payload = CreateUserRequest(name: name, email: email)
    }

    public var path: String { "users" }         // ← no /v1
    public var method: HTTPMethod { .post }
    public var body: (any Encodable & Sendable)? { payload }
}

public struct CreatePaymentEndpoint: Endpoint {
    public typealias Response = Payment
    public let amount: Decimal
    public let idempotencyKey: String?

    public init(amount: Decimal, idempotencyKey: String = UUID().uuidString) {
        self.amount = amount
        self.idempotencyKey = idempotencyKey
    }

    public var path: String { "payments" }      // ← no /v1
    public var method: HTTPMethod { .post }
    public var body: (any Encodable & Sendable)? {
        ["amount": amount] as [String: Decimal]
    }
}

// MARK: - Factory

public enum NetworkFactory {

    /// Production-ready client.
    ///
    /// Change `apiVersion` in one place when backend moves from v1 → v2.
    public static func makeProductionClient(
        baseURL: URL,
        apiVersion: APIVersion = .v1,
        tokenProvider: @escaping TokenProvider,
        refreshHandler: (@Sendable () async throws -> String)? = nil,
        authScheme: AuthScheme = .bearer,
        certificatePins: [String: [String]]? = nil
    ) -> NetworkClient {

        let config = NetworkConfiguration(
            baseURL: baseURL,
            apiVersion: apiVersion,
            environment: .production,
            timeout: 30,
            maxRetryAttempts: 3,
            injectRequestID: true,
            authScheme: authScheme,
            interceptors: [
                MetricsInterceptor { metric in
                    print("[Metrics] \(metric.method) \(metric.path) → \(metric.statusCode ?? -1) (\(Int(metric.durationMs))ms)")
                },
                ConcurrencyLimiterInterceptor(maxConcurrentPerHost: 6, maxConcurrentGlobal: 24),
                CircuitBreakerInterceptor(failureThreshold: 5, recoveryTimeout: 30, halfOpenMaxCalls: 1),
                AuthInterceptor(
                    tokenProvider: tokenProvider,
                    refreshHandler: refreshHandler,
                    refreshRetryPolicy: .once,
                    authScheme: authScheme
                ),
                IdempotencyInterceptor(),
                LoggingInterceptor(level: .headers),
                RetryInterceptor(maxAttempts: 3),
                CacheInterceptor(policy: .returnCacheDataElseLoad)
            ]
        )

        if let pins = certificatePins, !pins.isEmpty {
            let pinner = CertificatePinner(pins: pins)
            let delegate = PinningURLSessionDelegate(pinner: pinner)
            let session = URLSession(
                configuration: config.urlSessionConfiguration,
                delegate: delegate,
                delegateQueue: nil
            )
            return NetworkClient(configuration: config, session: session)
        }

        return NetworkClient(configuration: config)
    }

    public static func makeDevelopmentClient(
        baseURL: URL,
        apiVersion: APIVersion = .v1,
        tokenProvider: @escaping TokenProvider,
        authScheme: AuthScheme = .bearer
    ) -> NetworkClient {

        let config = NetworkConfiguration(
            baseURL: baseURL,
            apiVersion: apiVersion,
            environment: .development,
            timeout: 60,
            maxRetryAttempts: 2,
            authScheme: authScheme,
            interceptors: [
                LoggingInterceptor(level: .body),
                AuthInterceptor(tokenProvider: tokenProvider, authScheme: authScheme),
                IdempotencyInterceptor(),
                RetryInterceptor(maxAttempts: 2)
            ]
        )

        return NetworkClient(configuration: config)
    }
}

#endif
