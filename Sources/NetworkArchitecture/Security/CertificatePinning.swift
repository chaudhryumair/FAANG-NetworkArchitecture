import Foundation
import Security
import CryptoKit

/// Production-grade certificate (SPKI) pinning.
///
/// Pins the Subject Public Key Info (SPKI) hash of the leaf or intermediate
/// certificates. This is the approach used by most high-scale mobile clients
/// (more resilient than pinning the full certificate).
///
/// Usage:
/// ```swift
/// let pinner = CertificatePinner(pins: [
///     "api.example.com": [
///         "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=", // primary
///         "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB="  // backup
///     ]
/// ])
/// let delegate = PinningURLSessionDelegate(pinner: pinner)
/// let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
/// let client = NetworkClient(configuration: config, session: session)
/// ```
public struct CertificatePinner: Sendable {

    /// Host → set of allowed SPKI SHA-256 base64 hashes.
    public let pins: [String: Set<String>]

    /// When true, hosts without explicit pins are rejected.
    public let enforceForAllHosts: Bool

    public init(
        pins: [String: Set<String>],
        enforceForAllHosts: Bool = false
    ) {
        self.pins = pins
        self.enforceForAllHosts = enforceForAllHosts
    }

    /// Convenience initializer that accepts arrays.
    public init(
        pins: [String: [String]],
        enforceForAllHosts: Bool = false
    ) {
        self.pins = pins.mapValues { Set($0) }
        self.enforceForAllHosts = enforceForAllHosts
    }

    /// Validates the server trust against the configured pins.
    public func evaluate(serverTrust: SecTrust, host: String) -> Bool {
        // First perform the default system evaluation
        var error: CFError?
        let systemOK = SecTrustEvaluateWithError(serverTrust, &error)
        guard systemOK else { return false }

        guard let allowedPins = pins[host] else {
            // No pins configured for this host
            return !enforceForAllHosts
        }

        guard !allowedPins.isEmpty else { return false }

        // Extract certificates from the chain
        let certificateCount = SecTrustGetCertificateCount(serverTrust)
        guard certificateCount > 0 else { return false }

        for index in 0..<certificateCount {
            guard let certificate = SecTrustCopyCertificateAtIndex(serverTrust, index) else {
                continue
            }

            if let spkiHash = spkiSHA256Base64(for: certificate),
               allowedPins.contains(spkiHash) {
                return true
            }
        }

        return false
    }

    // MARK: - SPKI Hashing

    /// Computes the SHA-256 hash of the Subject Public Key Info (SPKI)
    /// and returns it as a base64 string. This matches the format used by
    /// most public pin generators and HPKP-style tools.
    public static func spkiSHA256Base64(for certificate: SecCertificate) -> String? {
        guard let publicKey = SecCertificateCopyKey(certificate) else {
            return nil
        }

        var error: Unmanaged<CFError>?
        guard let keyData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            return nil
        }

        // Build the SPKI structure manually for common key types.
        // For production we support RSA and EC keys which cover the vast majority of cases.
        let spkiData: Data
        if let attributes = SecKeyCopyAttributes(publicKey) as? [String: Any],
           let keyType = attributes[kSecAttrKeyType as String] as? String {

            if keyType == (kSecAttrKeyTypeRSA as String) {
                spkiData = rsaSPKI(publicKeyData: keyData)
            } else if keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) {
                spkiData = ecSPKI(publicKeyData: keyData)
            } else {
                // Fallback: hash the raw key data (less ideal but better than nothing)
                spkiData = keyData
            }
        } else {
            spkiData = keyData
        }

        let digest = SHA256.hash(data: spkiData)
        return Data(digest).base64EncodedString()
    }

    // Minimal ASN.1 DER helpers for SPKI construction.

    private static func rsaSPKI(publicKeyData: Data) -> Data {
        // AlgorithmIdentifier for rsaEncryption: 1.2.840.113549.1.1.1
        let algorithmIdentifier: [UInt8] = [
            0x30, 0x0d,
            0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01,
            0x05, 0x00
        ]

        let bitString = derBitString(publicKeyData)
        let algorithm = Data(algorithmIdentifier)
        let sequence = derSequence(algorithm + bitString)
        return sequence
    }

    private static func ecSPKI(publicKeyData: Data) -> Data {
        // AlgorithmIdentifier for id-ecPublicKey + prime256v1 (most common)
        // 1.2.840.10045.2.1 + 1.2.840.10045.3.1.7
        let algorithmIdentifier: [UInt8] = [
            0x30, 0x13,
            0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
            0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07
        ]

        let bitString = derBitString(publicKeyData)
        let algorithm = Data(algorithmIdentifier)
        let sequence = derSequence(algorithm + bitString)
        return sequence
    }

    private static func derSequence(_ content: Data) -> Data {
        var result = Data([0x30])
        result.append(derLength(content.count))
        result.append(content)
        return result
    }

    private static func derBitString(_ content: Data) -> Data {
        var result = Data([0x03])
        result.append(derLength(content.count + 1))
        result.append(0x00) // unused bits
        result.append(content)
        return result
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 128 {
            return Data([UInt8(length)])
        } else if length < 256 {
            return Data([0x81, UInt8(length)])
        } else {
            return Data([0x82, UInt8((length >> 8) & 0xff), UInt8(length & 0xff)])
        }
    }
}

// MARK: - URLSessionDelegate

/// URLSession delegate that enforces certificate pinning.
///
/// Thread-safe and designed to be shared across a single URLSession instance.
public final class PinningURLSessionDelegate: NSObject, URLSessionDelegate, Sendable {

    private let pinner: CertificatePinner

    public init(pinner: CertificatePinner) {
        self.pinner = pinner
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let serverTrust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        let host = challenge.protectionSpace.host

        if pinner.evaluate(serverTrust: serverTrust, host: host) {
            let credential = URLCredential(trust: serverTrust)
            completionHandler(.useCredential, credential)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

// Helper to keep older iOS availability clean
private func SecTrustCopyCertificateAtIndex(_ trust: SecTrust, _ index: CFIndex) -> SecCertificate? {
    if #available(iOS 15.0, macOS 12.0, *) {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              index < chain.count else {
            return nil
        }
        return chain[Int(index)]
    } else {
        return SecTrustGetCertificateAtIndex(trust, index)
    }
}
