import XCTest
@testable import NetworkArchitecture

/// Integration-style tests using the production MockURLProtocol harness.
final class MockURLProtocolTests: XCTestCase {

    private var client: NetworkClient!

    override func setUp() {
        super.setUp()

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [MockURLProtocol.self]

        let networkConfig = NetworkConfiguration(
            baseURL: URL(string: "https://api.test.com")!,
            environment: .development,
            timeout: 5,
            maxRetryAttempts: 1,
            interceptors: [
                LoggingInterceptor(level: .basic),
                IdempotencyInterceptor()
            ]
        )

        let session = URLSession(configuration: sessionConfig)
        client = NetworkClient(configuration: networkConfig, session: session)
    }

    override func tearDown() {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.simulatedLatency = 0
        client = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private struct TestUser: Codable, Sendable, Equatable {
        let id: String
        let name: String
    }

    private struct GetUser: Endpoint {
        typealias Response = TestUser
        let id: String
        var path: String { "/v1/users/\(id)" }
        var method: HTTPMethod { .get }
    }

    private struct CreateUser: Endpoint {
        typealias Response = TestUser
        let name: String
        var path: String { "/v1/users" }
        var method: HTTPMethod { .post }
        var body: (any Encodable & Sendable)? { ["name": name] }
    }

    // MARK: - Tests

    func testSuccessfulGET() async throws {
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.url?.absoluteString.contains("/v1/users/42") == true)

            return try MockURLProtocol.jsonResponse(
                url: request.url!,
                statusCode: 200,
                object: TestUser(id: "42", name: "Umair")
            )
        }

        let user = try await client.request(GetUser(id: "42"))
        XCTAssertEqual(user.id, "42")
        XCTAssertEqual(user.name, "Umair")
    }

    func testSuccessfulPOSTWithIdempotencyKey() async throws {
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Idempotency-Key"))

            return try MockURLProtocol.jsonResponse(
                url: request.url!,
                statusCode: 201,
                object: TestUser(id: "99", name: "Created")
            )
        }

        let user = try await client.request(CreateUser(name: "Created"))
        XCTAssertEqual(user.id, "99")
    }

    func testHTTPErrorMapping() async throws {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 404,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (response, Data())
        }

        do {
            _ = try await client.request(GetUser(id: "missing"))
            XCTFail("Expected notFound error")
        } catch let error as NetworkError {
            XCTAssertEqual(error, .notFound)
        }
    }

    func testRequestIDInjection() async throws {
        MockURLProtocol.requestHandler = { request in
            let requestID = request.value(forHTTPHeaderField: "X-Request-ID")
            let correlationID = request.value(forHTTPHeaderField: "X-Correlation-ID")
            XCTAssertNotNil(requestID)
            XCTAssertEqual(requestID, correlationID)

            return try MockURLProtocol.jsonResponse(
                url: request.url!,
                object: TestUser(id: "1", name: "Test")
            )
        }

        _ = try await client.request(GetUser(id: "1"))
    }

    func testEmptyResponse() async throws {
        struct NoContent: Endpoint {
            typealias Response = EmptyResponse
            var path: String { "/v1/logout" }
            var method: HTTPMethod { .post }
        }

        MockURLProtocol.requestHandler = { request in
            MockURLProtocol.emptyResponse(url: request.url!, statusCode: 204)
        }

        // Should not throw
        try await client.requestVoid(NoContent())
    }
}
