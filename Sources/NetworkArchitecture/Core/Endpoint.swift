import Foundation

/// Strongly-typed endpoint definition used by FAANG-scale apps.
///
/// - `path` must be **relative and version-agnostic**
///   Example: `"users/42"`  (NOT `"/v1/users/42"`)
/// - The client automatically prefixes the configured `APIVersion`.
public protocol Endpoint: Sendable {
    associatedtype Response: Decodable & Sendable

    /// Relative path without API version or leading slash preference.
    /// Examples: `"users"`, `"users/42"`, `"payments/intent"`
    var path: String { get }

    var method: HTTPMethod { get }
    var headers: [String: String] { get }
    var queryItems: [URLQueryItem]? { get }
    var body: (any Encodable & Sendable)? { get }

    /// Optional cache policy override for this specific endpoint.
    var cachePolicy: URLRequest.CachePolicy? { get }

    /// Whether this request requires authentication (default `true`).
    var requiresAuthentication: Bool { get }

    /// Optional explicit Idempotency-Key. When provided, IdempotencyInterceptor will use it.
    var idempotencyKey: String? { get }
}

public extension Endpoint {
    var headers: [String: String] { [:] }
    var queryItems: [URLQueryItem]? { nil }
    var body: (any Encodable & Sendable)? { nil }
    var cachePolicy: URLRequest.CachePolicy? { nil }
    var requiresAuthentication: Bool { true }
    var idempotencyKey: String? { nil }

    /// Builds the final path by combining API version + relative path.
    /// Handles extra/missing slashes safely.
    func resolvedPath(apiVersion: APIVersion) -> String {
        let version = apiVersion.pathPrefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let relative = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        if relative.isEmpty {
            return "/\(version)"
        }
        return "/\(version)/\(relative)"
    }
}
