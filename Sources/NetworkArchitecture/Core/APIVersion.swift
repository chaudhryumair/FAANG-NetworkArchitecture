import Foundation

/// Centralized API version. Change it in one place.
public enum APIVersion: String, Sendable, CaseIterable {
    case v1 = "v1"
    case v2 = "v2"
    case v3 = "v3"

    /// Path prefix used when building URLs (e.g. "/v1").
    public var pathPrefix: String {
        "/\(rawValue)"
    }

    /// Allows custom versions without modifying the enum.
    public static func custom(_ value: String) -> String {
        "/\(value.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
    }
}
