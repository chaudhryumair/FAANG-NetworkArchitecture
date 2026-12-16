import Foundation

/// Hybrid caching interceptor.
/// Leverages URLCache for HTTP-compliant caching and an optional in-memory layer
/// for ultra-hot responses (profile, feature flags, etc.).
///
/// When a pure memory hit occurs and the policy is `.returnCacheDataDontLoad`,
/// the interceptor short-circuits by filling `context.data` + a synthetic response
/// so the client never hits the network.
public struct CacheInterceptor: Interceptor {

    public enum Policy: Sendable {
        case ignore
        case returnCacheDataElseLoad
        case returnCacheDataDontLoad
        case reloadIgnoringLocalCacheData
    }

    private let policy: Policy
    private let memoryCache: NSCache<NSString, CacheEntry>
    private let memoryTTL: TimeInterval

    private final class CacheEntry: NSObject {
        let data: Data
        let storedAt: Date

        init(data: Data) {
            self.data = data
            self.storedAt = Date()
        }
    }

    public init(
        policy: Policy = .returnCacheDataElseLoad,
        memoryCapacity: Int = 50,
        memoryTTL: TimeInterval = 300
    ) {
        self.policy = policy
        self.memoryTTL = memoryTTL
        self.memoryCache = NSCache()
        self.memoryCache.countLimit = memoryCapacity
    }

    public func prepare(_ context: RequestContext) async throws {
        guard policy != .ignore, policy != .reloadIgnoringLocalCacheData else { return }
        guard context.request.httpMethod == "GET" else { return }

        let key = cacheKey(for: context.request)

        // Fast memory hit
        if let entry = memoryCache.object(forKey: key as NSString),
           Date().timeIntervalSince(entry.storedAt) < memoryTTL {

            context.data = entry.data
            context.metadata["cacheHit"] = "memory"

            // Short-circuit completely when DontLoad is requested
            if policy == .returnCacheDataDontLoad {
                // Provide a synthetic 200 response so the client can decode
                if let url = context.request.url {
                    context.response = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: ["X-Cache": "HIT-MEMORY"]
                    )
                }
                return
            }
        }

        switch policy {
        case .returnCacheDataDontLoad:
            context.request.cachePolicy = .returnCacheDataDontLoad
        case .returnCacheDataElseLoad:
            context.request.cachePolicy = .returnCacheDataElseLoad
        default:
            break
        }
    }

    public func process(_ context: RequestContext) async throws {
        guard policy != .ignore,
              context.request.httpMethod == "GET",
              let data = context.data,
              let status = context.statusCode,
              (200..<300).contains(status) else {
            return
        }

        // Do not re-store pure memory hits
        if context.metadata["cacheHit"] as? String == "memory" {
            return
        }

        let key = cacheKey(for: context.request)
        memoryCache.setObject(CacheEntry(data: data), forKey: key as NSString)
    }

    private func cacheKey(for request: URLRequest) -> String {
        request.url?.absoluteString ?? UUID().uuidString
    }
}
