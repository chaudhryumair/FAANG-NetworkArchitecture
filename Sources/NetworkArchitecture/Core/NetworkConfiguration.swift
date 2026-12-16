import Foundation

public enum NetworkEnvironment: String, Sendable, CaseIterable {
    case development
    case staging
    case production
}

public struct NetworkConfiguration: Sendable {

    public let baseURL: URL
    public let environment: NetworkEnvironment
    public let defaultHeaders: [String: String]
    public let timeout: TimeInterval
    public let waitsForConnectivity: Bool
    public let interceptors: [any Interceptor]
    public let decoder: JSONDecoder
    public let encoder: JSONEncoder
    public let urlSessionConfiguration: URLSessionConfiguration

    /// Maximum number of automatic retries driven by the client (in addition to auth refresh).
    public let maxRetryAttempts: Int

    /// Whether the client should automatically inject `X-Request-ID` / `X-Correlation-ID`.
    public let injectRequestID: Bool

    public init(
        baseURL: URL,
        environment: NetworkEnvironment = .production,
        defaultHeaders: [String: String] = [
            "Accept": "application/json",
            "Content-Type": "application/json"
        ],
        timeout: TimeInterval = 30,
        waitsForConnectivity: Bool = true,
        interceptors: [any Interceptor] = [],
        decoder: JSONDecoder = .networkDefault,
        encoder: JSONEncoder = .networkDefault,
        urlSessionConfiguration: URLSessionConfiguration? = nil,
        maxRetryAttempts: Int = 3,
        injectRequestID: Bool = true
    ) {
        self.baseURL = baseURL
        self.environment = environment
        self.defaultHeaders = defaultHeaders
        self.timeout = timeout
        self.waitsForConnectivity = waitsForConnectivity
        self.interceptors = interceptors
        self.decoder = decoder
        self.encoder = encoder
        self.maxRetryAttempts = max(0, maxRetryAttempts)
        self.injectRequestID = injectRequestID

        let config = urlSessionConfiguration ?? .default
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.waitsForConnectivity = waitsForConnectivity
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .useProtocolCachePolicy
        config.httpShouldUsePipelining = true

        // Reasonable default cache sizes used by high-scale apps
        if config.urlCache == nil {
            config.urlCache = URLCache(
                memoryCapacity: 20 * 1024 * 1024,   // 20 MB
                diskCapacity: 100 * 1024 * 1024,    // 100 MB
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
