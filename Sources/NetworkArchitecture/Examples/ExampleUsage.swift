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

// MARK: - Example Endpoints

public struct GetUserEndpoint: Endpoint {
    public typealias Response = User

    public let id: String

    public init(id: String) {
        self.id = id
    }

    public var path: String { "/v1/users/\(id)" }
    public var method: HTTPMethod { .get }
}

public struct ListUsersEndpoint: Endpoint {
    public typealias Response = [User]

    public var path: String { "/v1/users" }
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

    public var path: String { "/v1/users" }
    public var method: HTTPMethod { .post }
    public var body: (any Encodable & Sendable)? { payload }
}

/// Payment endpoint with a stable Idempotency-Key (mandatory for payment flows).
public struct CreatePaymentEndpoint: Endpoint {
    public typealias Response = Payment

    public let amount: Decimal
    public let idempotencyKey: String?

    public init(amount: Decimal, idempotencyKey: String = UUID().uuidString) {
        self.amount = amount
        self.idempotencyKey = idempotencyKey
    }

    public var path: String { "/v1/payments" }
    public var method: HTTPMethod { .post }
    public var body: (any Encodable & Sendable)? {
        ["amount": amount] as [String: Decimal]
    }
}

// MARK: - Factory (recommended DI pattern)

public enum NetworkFactory {

    /// Production-ready client with the full robustness stack.
    ///
    /// Recommended interceptor order:
    /// Metrics → ConcurrencyLimiter → CircuitBreaker → Auth → Idempotency → Logging → Retry → Cache
    public static func makeProductionClient(
        baseURL: URL,
        tokenProvider: @escaping TokenProvider,
        refreshHandler: (@Sendable () async throws -> String)? = nil,
        certificatePins: [String: [String]]? = nil
    ) -> NetworkClient {

        let config = NetworkConfiguration(
            baseURL: baseURL,
            environment: .production,
            timeout: 30,
            maxRetryAttempts: 3,
            injectRequestID: true,
            interceptors: [
                // 1. Metrics
                MetricsInterceptor { metric in
                    print("[Metrics] \(metric.method) \(metric.path) → \(metric.statusCode ?? -1) (\(Int(metric.durationMs))ms) retries=\(metric.retryCount)")
                },

                // 2. Concurrency limiter – protect device & backend
                ConcurrencyLimiterInterceptor(maxConcurrentPerHost: 6, maxConcurrentGlobal: 24),

                // 3. Circuit Breaker
                CircuitBreakerInterceptor(
                    failureThreshold: 5,
                    recoveryTimeout: 30,
                    halfOpenMaxCalls: 1
                ),

                // 4. Auth – single-flight token refresh
                AuthInterceptor(
                    tokenProvider: tokenProvider,
                    refreshHandler: refreshHandler,
                    refreshRetryPolicy: .once
                ),

                // 5. Idempotency
                IdempotencyInterceptor(),

                // 6. Logging (headers redacted)
                LoggingInterceptor(level: .headers),

                // 7. Retry
                RetryInterceptor(maxAttempts: 3),

                // 8. Cache
                CacheInterceptor(policy: .returnCacheDataElseLoad)
            ]
        )

        // Optional certificate pinning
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

    /// Lightweight client for development / previews.
    public static func makeDevelopmentClient(
        baseURL: URL,
        tokenProvider: @escaping TokenProvider
    ) -> NetworkClient {

        let config = NetworkConfiguration(
            baseURL: baseURL,
            environment: .development,
            timeout: 60,
            maxRetryAttempts: 2,
            interceptors: [
                LoggingInterceptor(level: .body),
                AuthInterceptor(tokenProvider: tokenProvider),
                IdempotencyInterceptor(),
                RetryInterceptor(maxAttempts: 2)
            ]
        )

        return NetworkClient(configuration: config)
    }
}

// MARK: - Usage Examples

/*

// 1. Create the client once (e.g. in a DI container or App dependency)
let client = NetworkFactory.makeProductionClient(
    baseURL: URL(string: "https://api.example.com")!,
    tokenProvider: { await TokenStore.shared.accessToken },
    refreshHandler: { try await TokenStore.shared.refresh() },
    certificatePins: [
        "api.example.com": [
            "PRIMARY_SPKI_BASE64_HASH",
            "BACKUP_SPKI_BASE64_HASH"
        ]
    ]
)

// 2. Simple GET
let user = try await client.request(GetUserEndpoint(id: "42"))

// 3. List with query params
let users = try await client.request(ListUsersEndpoint())

// 4. Create user (POST)
let newUser = try await client.request(
    CreateUserEndpoint(name: "Umair", email: "umair@example.com")
)

// 5. Payment with stable Idempotency-Key
let paymentKey = UUID().uuidString
let payment = try await client.request(
    CreatePaymentEndpoint(amount: 49.99, idempotencyKey: paymentKey)
)

// 6. Upload with progress
let progress = ProgressStream()
Task {
    for await update in progress.stream {
        print("Upload progress: \(Int(update.fractionCompleted * 100))%")
    }
}
let result = try await client.upload(
    CreatePaymentEndpoint(amount: 10),
    data: someLargeData,
    progress: progress
)

// 7. Download to file
let (fileURL, _) = try await client.downloadFile(for: someURLRequest)

// Notes:
// - Token refresh is single-flight and automatically retries the original request once.
// - Circuit breaker + concurrency limiter protect against cascading failures and overload.
// - Idempotency-Key is injected automatically for unsafe methods.
// - X-Request-ID / X-Correlation-ID are injected automatically.
// - Authorization headers are redacted in logs.
// - Certificate pinning is optional and production-ready (SPKI).

*/

#endif
