import Foundation

/// Production-quality `URLProtocol` mock for deterministic networking tests.
///
/// Register once in your test setup:
/// ```swift
/// MockURLProtocol.requestHandler = { request in
///     let response = HTTPURLResponse(url: request.url!, statusCode: 200, ...)
///     let data = Data("{\"id\":\"1\"}".utf8)
///     return (response, data)
/// }
/// let config = URLSessionConfiguration.ephemeral
/// config.protocolClasses = [MockURLProtocol.self]
/// let session = URLSession(configuration: config)
/// let client = NetworkClient(configuration: networkConfig, session: session)
/// ```
public final class MockURLProtocol: URLProtocol, @unchecked Sendable {

    public typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    /// Global handler used by all instances. Set this in each test.
    public static var requestHandler: RequestHandler?

    /// Optional delay to simulate network latency (seconds).
    public static var simulatedLatency: TimeInterval = 0

    public override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    public override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    public override func startLoading() {
        guard let handler = MockURLProtocol.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }

        let request = self.request

        Task { [weak self] in
            guard let self else { return }

            if MockURLProtocol.simulatedLatency > 0 {
                try? await Task.sleep(nanoseconds: UInt64(MockURLProtocol.simulatedLatency * 1_000_000_000))
            }

            do {
                let (response, data) = try handler(request)
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    public override func stopLoading() {
        // Nothing to clean up for the mock.
    }

    // MARK: - Helpers

    /// Convenience to build a JSON response.
    public static func jsonResponse(
        url: URL,
        statusCode: Int = 200,
        object: some Encodable,
        headers: [String: String] = ["Content-Type": "application/json"]
    ) throws -> (HTTPURLResponse, Data) {
        let data = try JSONEncoder().encode(object)
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (response, data)
    }

    /// Convenience for empty / 204 responses.
    public static func emptyResponse(
        url: URL,
        statusCode: Int = 204
    ) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (response, Data())
    }
}
