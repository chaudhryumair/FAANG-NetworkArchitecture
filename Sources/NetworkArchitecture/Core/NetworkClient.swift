import Foundation

/// Actor-isolated networking client — the single source of truth.
/// Fully Swift 6 strict-concurrency safe.
///
/// Responsibilities:
/// - Builds typed requests from Endpoints
/// - Runs the interceptor chain (prepare → execute → process)
/// - Owns the automatic retry loop (transient failures + auth refresh)
/// - Propagates cancellation and request correlation IDs
public actor NetworkClient {

    private let configuration: NetworkConfiguration
    private let session: URLSession
    private let interceptors: [any Interceptor]

    /// Creates a client. Optionally inject a pre-configured `URLSession`
    /// (useful for background sessions or unit tests).
    public init(
        configuration: NetworkConfiguration,
        session: URLSession? = nil
    ) {
        self.configuration = configuration
        self.interceptors = configuration.interceptors
        self.session = session ?? URLSession(configuration: configuration.urlSessionConfiguration)
    }

    // MARK: - Public API

    /// Performs a typed request with automatic retries and auth-refresh handling.
    public func request<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        try await performWithRetry(endpoint)
    }

    /// Fire-and-forget style request when you don't need the decoded body.
    public func requestVoid<E: Endpoint>(_ endpoint: E) async throws where E.Response == EmptyResponse {
        _ = try await request(endpoint)
    }

    /// Raw data request (useful for downloads or non-JSON payloads).
    public func requestData(for urlRequest: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let context = RequestContext(request: urlRequest)
        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        try Task.checkCancellation()

        let (data, response) = try await session.data(for: context.request)
        context.data = data
        context.response = response

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }
        return (data, http)
    }

    // MARK: - Retry Loop

    private func performWithRetry<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        var attempt = 0
        var isAuthRetry = false
        var lastError: Error?

        while true {
            try Task.checkCancellation()

            do {
                return try await performSingleAttempt(endpoint, isAuthRetry: isAuthRetry, attempt: attempt)
            } catch let error as NetworkError {
                lastError = error

                // Auth refresh already happened inside the attempt → retry once transparently
                if !isAuthRetry, error == .unauthorized {
                    // The AuthInterceptor may have set authRefreshed; the next call will use the new token.
                    // We still allow one full re-execution.
                }

                // Decide whether to retry
                let canRetry = error.isRetryable && attempt < configuration.maxRetryAttempts

                if canRetry {
                    attempt += 1
                    let delay = calculateBackoff(attempt: attempt, error: error)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }

                throw error
            } catch is CancellationError {
                throw NetworkError.cancelled
            } catch {
                throw NetworkError.unknown(error)
            }
        }
    }

    // MARK: - Single Attempt

    private func performSingleAttempt<E: Endpoint>(
        _ endpoint: E,
        isAuthRetry: Bool,
        attempt: Int
    ) async throws -> E.Response {

        let urlRequest = try buildURLRequest(for: endpoint)
        let context = RequestContext(request: urlRequest)
        context.retryCount = attempt

        // Propagate explicit idempotency key
        if let key = endpoint.idempotencyKey {
            context.metadata["idempotencyKey"] = key
        }

        injectRequestIDIfNeeded(into: context)

        // 1. Prepare interceptors (left → right)
        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        // Short-circuit if an interceptor already supplied a response (e.g. memory cache)
        if let data = context.data, context.response != nil {
            return try decode(data: data, as: E.Response.self)
        }

        // 2. Execute
        try Task.checkCancellation()

        do {
            let (data, response) = try await session.data(for: context.request)
            context.data = data
            context.response = response
        } catch let urlError as URLError {
            context.error = urlError
            if urlError.code == .cancelled {
                throw NetworkError.cancelled
            }
            throw mapTransportError(urlError)
        } catch is CancellationError {
            throw NetworkError.cancelled
        } catch {
            context.error = error
            throw NetworkError.unknown(error)
        }

        // 3. Process interceptors (right → left)
        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        // 4. Transparent retry after successful token refresh (exactly once)
        if !isAuthRetry, context.authRefreshed {
            return try await performSingleAttempt(endpoint, isAuthRetry: true, attempt: attempt)
        }

        // 5. Validate HTTP status
        guard let httpResponse = context.httpResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            var mapped = NetworkError.map(statusCode: httpResponse.statusCode, data: context.data)

            // Enrich 429 with Retry-After when present
            if case .tooManyRequests = mapped,
               let retryAfter = parseRetryAfter(from: httpResponse) {
                mapped = .tooManyRequests(retryAfter: retryAfter)
            }

            throw mapped
        }

        // 6. Decode (handle empty bodies for 204 / EmptyResponse)
        let data = context.data ?? Data()

        if E.Response.self == EmptyResponse.self, data.isEmpty {
            // Safe force-cast because we just checked the type
            return EmptyResponse() as! E.Response
        }

        return try decode(data: data, as: E.Response.self)
    }

    // MARK: - Helpers

    private func buildURLRequest<E: Endpoint>(for endpoint: E) throws -> URLRequest {
        var components = URLComponents(
            url: configuration.baseURL.appendingPathComponent(endpoint.path),
            resolvingAgainstBaseURL: false
        )

        if let queryItems = endpoint.queryItems, !queryItems.isEmpty {
            components?.queryItems = queryItems
        }

        guard let url = components?.url else {
            throw NetworkError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = endpoint.method.rawValue
        request.timeoutInterval = configuration.timeout

        // Default headers
        for (key, value) in configuration.defaultHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Endpoint-specific headers override
        for (key, value) in endpoint.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // Explicit Idempotency-Key from Endpoint (stable across retries)
        if let key = endpoint.idempotencyKey {
            request.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        }

        if let cachePolicy = endpoint.cachePolicy {
            request.cachePolicy = cachePolicy
        }

        if let body = endpoint.body {
            do {
                request.httpBody = try configuration.encoder.encode(body)
            } catch {
                throw NetworkError.encoding(error)
            }
        }

        return request
    }

    private func injectRequestIDIfNeeded(into context: RequestContext) {
        guard configuration.injectRequestID else { return }

        let id = context.requestID ?? UUID().uuidString
        context.requestID = id

        if context.request.value(forHTTPHeaderField: "X-Request-ID") == nil {
            context.request.setValue(id, forHTTPHeaderField: "X-Request-ID")
        }
        if context.request.value(forHTTPHeaderField: "X-Correlation-ID") == nil {
            context.request.setValue(id, forHTTPHeaderField: "X-Correlation-ID")
        }
    }

    private func decode<T: Decodable>(data: Data, as type: T.Type) throws -> T {
        do {
            return try configuration.decoder.decode(T.self, from: data)
        } catch {
            throw NetworkError.decoding(error)
        }
    }

    private func mapTransportError(_ error: URLError) -> NetworkError {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            return .noConnectivity
        case .timedOut:
            return .timeout
        case .cancelled:
            return .cancelled
        default:
            return .transport(error)
        }
    }

    private func calculateBackoff(attempt: Int, error: NetworkError) -> TimeInterval {
        // Honor Retry-After when present
        if case .tooManyRequests(let retryAfter) = error, let retryAfter {
            return min(retryAfter, 60)
        }

        // Exponential backoff with full jitter (AWS-style)
        let base: TimeInterval = 0.5
        let maxDelay: TimeInterval = 30
        let exp = min(maxDelay, base * pow(2.0, Double(attempt)))
        return Double.random(in: 0...exp)
    }

    private func parseRetryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else {
            return nil
        }
        if let seconds = TimeInterval(header) {
            return seconds
        }
        // Basic HTTP-date support could be added; most mobile APIs use delta-seconds.
        return nil
    }
}

/// Empty response type for endpoints that return no body (204, etc.).
public struct EmptyResponse: Decodable, Sendable {}
