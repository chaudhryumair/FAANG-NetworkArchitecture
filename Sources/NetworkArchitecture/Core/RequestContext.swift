import Foundation

/// Mutable context that travels through the interceptor chain.
///
/// Designed for sequential interceptor execution (prepare left-to-right,
/// process right-to-left). Marked `@unchecked Sendable` because the
/// ownership model guarantees a single request owns the context at any time.
/// Do not share the same instance across concurrent tasks.
public final class RequestContext: @unchecked Sendable {

    public var request: URLRequest
    public var response: URLResponse?
    public var data: Data?
    public var error: Error?
    public var retryCount: Int = 0
    public var metadata: [String: any Sendable] = [:]

    /// Optional task metrics captured after the network call (when available).
    public var taskMetrics: URLSessionTaskMetrics?

    public init(request: URLRequest) {
        self.request = request
    }

    public var httpResponse: HTTPURLResponse? {
        response as? HTTPURLResponse
    }

    public var statusCode: Int? {
        httpResponse?.statusCode
    }

    /// Convenience for interceptors that want to signal a retry is desired.
    public var shouldRetry: Bool {
        get { metadata["shouldRetry"] as? Bool ?? false }
        set { metadata["shouldRetry"] = newValue }
    }

    /// Delay requested by an interceptor before the next attempt (seconds).
    public var retryDelay: TimeInterval? {
        get { metadata["retryDelay"] as? TimeInterval }
        set { metadata["retryDelay"] = newValue }
    }

    /// Whether a successful token refresh occurred for this request.
    public var authRefreshed: Bool {
        get { metadata["authRefreshed"] as? Bool ?? false }
        set { metadata["authRefreshed"] = newValue }
    }

    /// Stable request / correlation identifier.
    public var requestID: String? {
        get { metadata["requestID"] as? String }
        set { metadata["requestID"] = newValue }
    }
}
