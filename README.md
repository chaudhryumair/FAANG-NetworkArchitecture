# FAANG-Level Network Architecture

**Production-grade, zero-dependency networking layer used by top 1% iOS apps.**

Built with modern Swift 6 concurrency, actor isolation, and an interceptor middleware architecture inspired by systems running at Netflix, Uber, Airbnb, and similar scale.

## Features

| Feature | Status |
|---------|--------|
| Swift 6 Strict Concurrency | ✅ |
| Actor-isolated client | ✅ |
| Interceptor / Middleware chain | ✅ |
| Typed Endpoints + Generics | ✅ |
| Async/Await only | ✅ |
| **Real automatic retry loop** (exponential backoff + full jitter + `Retry-After`) | ✅ |
| Single-flight Token Refresh | ✅ |
| Configurable Refresh Retry Policy (`.none` / `.once`) | ✅ |
| **Automatic retry after successful token refresh** | ✅ |
| **Circuit Breaker** (with half-open concurrency limit) | ✅ |
| **Client-side Concurrency Limiter** (per-host + global) | ✅ |
| **Idempotency-Key support** | ✅ |
| Hybrid Caching (Memory + URLCache) with short-circuit | ✅ |
| **Certificate Pinning (SPKI)** | ✅ |
| **Upload / Download with Progress** | ✅ |
| Comprehensive typed errors | ✅ |
| Configurable environments + max retry attempts | ✅ |
| Logging levels with **header redaction** | ✅ |
| Metrics / Observability hooks (request ID, size, retries) | ✅ |
| Automatic `X-Request-ID` / `X-Correlation-ID` injection | ✅ |
| **URLProtocol test harness** | ✅ |
| Zero third-party dependencies | ✅ |
| Fully testable / mockable (injectable URLSession) | ✅ |

## Architecture Overview

```
┌─────────────────────────────────────────────────────────────┐
│                     NetworkClient (Actor)                   │
│  ┌─────────────┐  ┌─────────────┐  ┌─────────────────────┐  │
│  │ Interceptors│→ │ URLSession  │→ │ Response Validation │  │
│  │  (Chain)    │  │ (+ Pinning) │  │ + Decoding          │  │
│  └─────────────┘  └─────────────┘  └─────────────────────┘  │
│                         ↑                                   │
│                   Retry Loop (owned by client)              │
└─────────────────────────────────────────────────────────────┘
         ▲
         │
   ┌─────┴─────┐
   │ Endpoints │  (protocol + associatedtype Response)
   └───────────┘
```

### Recommended Interceptor Order (production)

1. **MetricsInterceptor** – start timer / correlate request ID  
2. **ConcurrencyLimiterInterceptor** – protect device & backend  
3. **CircuitBreakerInterceptor** – fail fast when a host is unhealthy  
4. **AuthInterceptor** – inject Bearer token + handle 401 refresh  
5. **IdempotencyInterceptor** – protect non-safe methods  
6. **LoggingInterceptor** – structured logs (Authorization redacted)  
7. **RetryInterceptor** – records intent + delay  
8. **CacheInterceptor** – serve from cache or store  
9. Core request execution (with client-owned retry loop)

## Quick Start

```swift
import NetworkArchitecture

let client = NetworkFactory.makeProductionClient(
    baseURL: URL(string: "https://api.example.com")!,
    tokenProvider: { await TokenStore.shared.accessToken },
    refreshHandler: { try await TokenStore.shared.refresh() },
    certificatePins: [
        "api.example.com": [
            "PRIMARY_SPKI_SHA256_BASE64",
            "BACKUP_SPKI_SHA256_BASE64"
        ]
    ]
)

let user = try await client.request(GetUserEndpoint(id: "42"))
```

### Upload with Progress

```swift
let progress = ProgressStream()

Task {
    for await update in progress.stream {
        print("Progress: \(Int(update.fractionCompleted * 100))%")
    }
}

let result = try await client.upload(
    someEndpoint,
    data: largeData,
    progress: progress
)
```

### Download

```swift
// To memory
let (data, response) = try await client.downloadData(for: request, progress: progress)

// To temporary file (better for large assets)
let (fileURL, response) = try await client.downloadFile(for: request, progress: progress)
```

## Certificate Pinning (SPKI)

```swift
let pinner = CertificatePinner(pins: [
    "api.example.com": [
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", // primary
        "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="  // backup
    ]
])

let delegate = PinningURLSessionDelegate(pinner: pinner)
let session = URLSession(
    configuration: config.urlSessionConfiguration,
    delegate: delegate,
    delegateQueue: nil
)

let client = NetworkClient(configuration: config, session: session)
```

Generate pins with common tools (`openssl`, `sslyze`, or online SPKI generators). Always include at least one backup pin.

## Concurrency Limiter

```swift
ConcurrencyLimiterInterceptor(
    maxConcurrentPerHost: 6,
    maxConcurrentGlobal: 24
)
```

Prevents thundering herds and protects both the device radio and your backend.

## Testing with MockURLProtocol

```swift
MockURLProtocol.requestHandler = { request in
    try MockURLProtocol.jsonResponse(
        url: request.url!,
        statusCode: 200,
        object: MyModel(...)
    )
}

let sessionConfig = URLSessionConfiguration.ephemeral
sessionConfig.protocolClasses = [MockURLProtocol.self]
let session = URLSession(configuration: sessionConfig)

let client = NetworkClient(configuration: config, session: session)
```

## Core Components

### `Endpoint` Protocol
Strongly typed requests. Associated `Response` removes casting.  
Supports optional `idempotencyKey` for payment / ride-request safety.

### `NetworkClient` (Actor)
Single source of truth. All mutable state is isolated. Safe under Swift 6.  
**Owns the retry loop** (exponential backoff + full jitter + `Retry-After`).  
**Automatically re-executes the original request once after a successful token refresh.**  
Supports upload / download with progress streams.  
Automatically injects `X-Request-ID` / `X-Correlation-ID`.

### AuthInterceptor & RefreshRetryPolicy

```swift
public enum RefreshRetryPolicy: Sendable {
    case none   // fail fast (default)
    case once   // retry the refresh exactly once
}
```

- Multiple concurrent 401s share one refresh `Task` (single-flight).
- On successful refresh the original request is transparently retried once.

### CircuitBreakerInterceptor

Tracks consecutive failures per host with proper half-open probe limiting.

### Error Model
```swift
enum NetworkError: Error, Sendable {
    case invalidURL
    case invalidResponse
    case httpError(statusCode: Int, data: Data?)
    case decoding(Error)
    case transport(URLError)
    case cancelled
    case unauthorized
    case circuitOpen(host: String, retryAfter: TimeInterval)
    case certificatePinningFailed
    // ...
}
```

## Production Recommendations

- Always inject a real `URLSession` configuration with proper `URLCache`, `waitsForConnectivity`, and timeout values.
- Use background `URLSession` only for large downloads / uploads (inject via `NetworkClient(configuration:session:)`).
- Prefer `async let` / `TaskGroup` for parallel independent requests.
- Keep interceptors pure and side-effect free where possible.
- **Always enable certificate pinning** in production builds for security-sensitive apps.
- Instrument with your observability stack via `MetricsInterceptor`.
- For payment / ride apps always supply a stable `idempotencyKey` on the Endpoint.
- `Authorization`, `Cookie`, and similar headers are automatically redacted in logs.

## Installation

### Swift Package Manager

```swift
.package(url: "https://github.com/chaudhryumair/FAANG-NetworkArchitecture.git", from: "1.0.0")
```

## License

MIT

---

Built for the top 1% of iOS applications.
