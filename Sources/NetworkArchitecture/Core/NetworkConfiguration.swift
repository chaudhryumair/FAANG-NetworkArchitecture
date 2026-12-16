import Foundation

public enum NetworkEnvironment: String, Sendable, CaseIterable {
    case development
    case staging
    case production
}

/// How the Authorization header should be formatted.
public enum AuthScheme: Sendable {
    /// `Authorization: Bearer <token>`
    case bearer
    /// `Authorization: Token <token>`
    case token
    /// `Authorization: <token>` (raw)
    case raw
    /// Custom prefix, e.g. `.custom("JWT")` → `Authorization: JWT <token>`
    case custom(prefix: String)

    public func value(for token: String) -> String {
        switch self {
        case .bearer:
            return "Bearer \(token)"
        case .token:
            return "Token \(token)"
        case .raw:
            return token
        case .custom(let prefix):
            return "\(prefix) \(token)"
        }
    }
}

public struct NetworkConfiguration: Sendable {

    public let baseURL: URL
    public let apiVersion: APIVersion
    public let environment: NetworkEnvironment
    public let defaultHeaders: [String: String]
    public let timeout: TimeInterval
    public let waitsForConnectivity: Bool
    public let interceptors: [any Interceptor]
    public let decoder: JSONDecoder
    public let encoder: JSONEncoder
    public let urlSessionConfiguration: URLSessionConfiguration

    /// Maximum number of automatic retries driven by the client.
    public let maxRetryAttempts: Int

    /// Whether the client should automatically inject request / correlation IDs.
    public let injectRequestID: Bool

    /// Header name used for request ID (default `X-Request-ID`).
    public let requestIDHeader: String

    /// Header name used for correlation ID (default `X-Correlation-ID`).
    public let correlationIDHeader: String

    /// Authorization scheme used by AuthInterceptor.
    public let authScheme: AuthScheme

    public init(
        baseURL: URL,
        apiVersion: APIVersion = .v1,
        environment: NetworkEnvironment = .production,
        defaultHeaders: [String: String] = [
            "Accept": "application/json"
            // NOTE: Content-Type is intentionally NOT set here.
            // It is applied only when a body is present.
        ],
        timeout: TimeInterval = 30,
        waitsForConnectivity: Bool = true,
        interceptors: [any Interceptor] = [],
        decoder: JSONDecoder = .networkDefault,
        encoder: JSONEncoder = .networkDefault,
        urlSessionConfiguration: URLSessionConfiguration? = nil,
        maxRetryAttempts: Int = 3,
        injectRequestID: Bool = true,
        requestIDHeader: String = "X-Request-ID",
        correlationIDHeader: String = "X-Correlation-ID",
        authScheme: AuthScheme = .bearer
    ) {
        self.baseURL = baseURL
        self.apiVersion = apiVersion
        self.environment = environment
        self.defaultHeaders = defaultHeaders
        self.timeout = timeout
        self.waitsForConnectivity = waitsForConnectivity
        self.interceptors = interceptors
        self.decoder = decoder
        self.encoder = encoder
        self.maxRetryAttempts = max(0, maxRetryAttempts)
        self.injectRequestID = injectRequestID
        self.requestIDHeader = requestIDHeader
        self.correlationIDHeader = correlationIDHeader
        self.authScheme = authScheme

        let config = urlSessionConfiguration ?? .default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.waitsForConnectivity = waitsForConnectivity
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .useProtocolCachePolicy
        config.httpShouldUsePipelining = true

        if config.urlCache == nil {
            config.urlCache = URLCache(
                memoryCapacity: 20 * 1024 * 1024,
                diskCapacity: 100 * 1024 * 1024,
                diskPath: "NetworkArchitectureCache"
            )
        }

        self.urlSessionConfiguration = config
    }
}

public extension JSONDecoder {
    static var networkDefault: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

public extension JSONEncoder {
    static var networkDefault: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
