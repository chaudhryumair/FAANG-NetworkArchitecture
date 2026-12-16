import Foundation

/// Progress information for uploads and downloads.
public struct TransferProgress: Sendable {
    public let completedBytes: Int64
    public let totalBytes: Int64?

    public var fractionCompleted: Double {
        guard let total = totalBytes, total > 0 else { return 0 }
        return min(1.0, Double(completedBytes) / Double(total))
    }

    public init(completedBytes: Int64, totalBytes: Int64?) {
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }
}

/// A continuation-based progress stream that can be observed from the outside.
public struct ProgressStream: Sendable {
    public let stream: AsyncStream<TransferProgress>
    internal let continuation: AsyncStream<TransferProgress>.Continuation

    public init() {
        var cont: AsyncStream<TransferProgress>.Continuation!
        self.stream = AsyncStream { continuation in
            cont = continuation
        }
        self.continuation = cont
    }

    public func yield(_ progress: TransferProgress) {
        continuation.yield(progress)
    }

    public func finish() {
        continuation.finish()
    }
}
