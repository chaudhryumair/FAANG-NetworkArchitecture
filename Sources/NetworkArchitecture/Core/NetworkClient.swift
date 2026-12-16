import Foundation

/// Actor-isolated networking client — the single source of truth.
/// Fully Swift 6 strict-concurrency safe.
public actor NetworkClient {

    private let configuration: NetworkConfiguration
    private let session: URLSession
    private let interceptors: [any Interceptor]

    public init(
        configuration: NetworkConfiguration,
        session: URLSession? = nil
    ) {
        self.configuration = configuration
        self.interceptors = configuration.interceptors
        self.session = session ?? URLSession(configuration: configuration.urlSessionConfiguration)
    }

    // MARK: - Public API – Typed Requests

    public func request<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        try await performWithRetry(endpoint)
    }

    public func requestVoid<E: Endpoint>(_ endpoint: E) async throws where E.Response == EmptyResponse {
        _ = try await request(endpoint)
    }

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

    // MARK: - Upload

    public func upload<E: Endpoint>(
        _ endpoint: E,
        data: Data? = nil,
        progress: ProgressStream? = nil
    ) async throws -> E.Response {

        var urlRequest = try buildURLRequest(for: endpoint)

        if let data {
            urlRequest.httpBody = data
            if urlRequest.value(forHTTPHeaderField: "Content-Type") == nil {
                urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
        }

        let context = RequestContext(request: urlRequest)
        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        try Task.checkCancellation()

        let bodyData = context.request.httpBody ?? Data()
        let totalBytes = Int64(bodyData.count)

        let (responseData, response) = try await session.upload(for: context.request, from: bodyData)

        progress?.yield(TransferProgress(completedBytes: totalBytes, totalBytes: totalBytes))
        progress?.finish()

        context.data = responseData
        context.response = response

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            throw NetworkError.map(statusCode: http.statusCode, data: responseData)
        }

        if E.Response.self == EmptyResponse.self, responseData.isEmpty {
            return EmptyResponse() as! E.Response
        }

        return try decode(data: responseData, as: E.Response.self)
    }

    public func uploadFile<E: Endpoint>(
        _ endpoint: E,
        fileURL: URL,
        progress: ProgressStream? = nil
    ) async throws -> E.Response {

        var urlRequest = try buildURLRequest(for: endpoint)
        urlRequest.httpBody = nil

        let context = RequestContext(request: urlRequest)
        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        try Task.checkCancellation()

        let (responseData, response) = try await session.upload(for: context.request, fromFile: fileURL)

        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let size = attrs[.size] as? Int64 {
            progress?.yield(TransferProgress(completedBytes: size, totalBytes: size))
        }
        progress?.finish()

        context.data = responseData
        context.response = response

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200..<300).contains(http.statusCode) else {
            throw NetworkError.map(statusCode: http.statusCode, data: responseData)
        }

        if E.Response.self == EmptyResponse.self, responseData.isEmpty {
            return EmptyResponse() as! E.Response
        }

        return try decode(data: responseData, as: E.Response.self)
    }

    // MARK: - Download

    public func downloadData(
        for urlRequest: URLRequest,
        progress: ProgressStream? = nil
    ) async throws -> (Data, HTTPURLResponse) {

        let context = RequestContext(request: urlRequest)
        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        try Task.checkCancellation()

        let (asyncBytes, response) = try await session.bytes(for: context.request)

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        let expectedLength = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        var buffer = Data()
        buffer.reserveCapacity(expectedLength.map(Int.init) ?? 16_384)

        var received: Int64 = 0
        for try await byte in asyncBytes {
            buffer.append(byte)
            received += 1

            if received % 8192 == 0 || (expectedLength != nil && received == expectedLength) {
                progress?.yield(TransferProgress(completedBytes: received, totalBytes: expectedLength))
            }
        }

        progress?.yield(TransferProgress(completedBytes: received, totalBytes: expectedLength ?? received))
        progress?.finish()

        context.data = buffer
        context.response = response

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw NetworkError.map(statusCode: http.statusCode, data: buffer)
        }

        return (buffer, http)
    }

    public func downloadFile(
        for urlRequest: URLRequest,
        progress: ProgressStream? = nil
    ) async throws -> (URL, HTTPURLResponse) {

        let context = RequestContext(request: urlRequest)
        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        try Task.checkCancellation()

        let (tempURL, response) = try await session.download(for: context.request)

        guard let http = response as? HTTPURLResponse else {
            throw NetworkError.invalidResponse
        }

        if let attrs = try? FileManager.default.attributesOfItem(atPath: tempURL.path),
           let size = attrs[.size] as? Int64 {
            progress?.yield(TransferProgress(completedBytes: size, totalBytes: size))
        }
        progress?.finish()

        context.response = response

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        guard (200..<300).contains(http.statusCode) else {
            throw NetworkError.map(statusCode: http.statusCode, data: nil)
        }

        return (tempURL, http)
    }

    // MARK: - Retry Loop

    private func performWithRetry<E: Endpoint>(_ endpoint: E) async throws -> E.Response {
        var attempt = 0

        while true {
            try Task.checkCancellation()

            do {
                return try await performSingleAttempt(endpoint, isAuthRetry: false, attempt: attempt)
            } catch let error as NetworkError {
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

        // Propagate endpoint-level flags so interceptors can respect them
        context.metadata["requiresAuthentication"] = endpoint.requiresAuthentication

        if let key = endpoint.idempotencyKey {
            context.metadata["idempotencyKey"] = key
        }

        injectRequestIDIfNeeded(into: context)

        for interceptor in interceptors {
            try await interceptor.prepare(context)
        }

        if let data = context.data, context.response != nil {
            return try decode(data: data, as: E.Response.self)
        }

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

        for interceptor in interceptors.reversed() {
            try await interceptor.process(context)
        }

        if !isAuthRetry, context.authRefreshed {
            return try await performSingleAttempt(endpoint, isAuthRetry: true, attempt: attempt)
        }

        guard let httpResponse = context.httpResponse else {
            throw NetworkError.invalidResponse
        }

        guard (200..<300).contains(httpResponse.statusCode) else {
            var mapped = NetworkError.map(statusCode: httpResponse.statusCode, data: context.data)

            if case .tooManyRequests = mapped,
               let retryAfter = parseRetryAfter(from: httpResponse) {
                mapped = .tooManyRequests(retryAfter: retryAfter)
            }

            throw mapped
        }

        let data = context.data ?? Data()

        if E.Response.self == EmptyResponse.self, data.isEmpty {
            return EmptyResponse() as! E.Response
        }

        return try decode(data: data, as: E.Response.self)
    }

    // MARK: - Helpers

    private func buildURLRequest<E: Endpoint>(for endpoint: E) throws -> URLRequest {
        // Version-aware, slash-safe path
        let resolvedPath = endpoint.resolvedPath(apiVersion: configuration.apiVersion)

        guard var components = URLComponents(
            url: configuration.baseURL,
            resolvingAgainstBaseURL: false
        ) else {
            throw NetworkError.invalidURL
        }

        // Safely append path
        let basePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullPath = [basePath, resolvedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))]
            .filter { !$0.isEmpty }
            .joined(separator: "/")

        components.path = "/" + fullPath

        if let queryItems = endpoint.queryItems, !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        guard let url = components.url else {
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

        if let key = endpoint.idempotencyKey {
            request.setValue(key, forHTTPHeaderField: "Idempotency-Key")
        }

        if let cachePolicy = endpoint.cachePolicy {
            request.cachePolicy = cachePolicy
        }

        // Body + Content-Type only when present
        if let body = endpoint.body {
            do {
                request.httpBody = try configuration.encoder.encode(body)
                // Only set Content-Type if the caller did not already provide one
                if request.value(forHTTPHeaderField: "Content-Type") == nil {
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                }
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

        if context.request.value(forHTTPHeaderField: configuration.requestIDHeader) == nil {
            context.request.setValue(id, forHTTPHeaderField: configuration.requestIDHeader)
        }
        if context.request.value(forHTTPHeaderField: configuration.correlationIDHeader) == nil {
            context.request.setValue(id, forHTTPHeaderField: configuration.correlationIDHeader)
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
        if case .tooManyRequests(let retryAfter) = error, let retryAfter {
            return min(retryAfter, 60)
        }

        let base: TimeInterval = 0.5
        let maxDelay: TimeInterval = 30
        let exp = min(maxDelay, base * pow(2.0, Double(attempt)))
        return Double.random(in: 0...exp)
    }

    private func parseRetryAfter(from response: HTTPURLResponse) -> TimeInterval? {
        guard let header = response.value(forHTTPHeaderField: "Retry-After") else {
            return nil
        }
        return TimeInterval(header)
    }
}

public struct EmptyResponse: Decodable, Sendable {}
