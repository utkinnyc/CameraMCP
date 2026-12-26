import CryptoKit
import Foundation
import Security

/// Who this phone is to the relay, and the certificate agents check when they connect.
///
/// - A random secret, kept in the keychain. The relay names the phone after a hash of it
///   (`id`), so whoever holds the secret owns `<id>.<domain>`.
/// - A P-256 key for TLS, created in the keychain. It never leaves the phone: the relay only
///   ever sees its public half, inside a signed certificate request.
/// - The certificate the relay obtains for that key, plus its intermediates.
///
/// Everything lives under `namespace`, so tests don't touch the app's own identity.
final class RelayIdentity {
    let namespace: String
    private var tag: Data { Data("\(namespace).tls-key".utf8) }

    init(namespace: String = "com.example.cameramcp.relay") {
        self.namespace = namespace
    }

    // MARK: Secret and name

    func secret() throws -> String {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: namespace,
                                      kSecAttrAccount: "secret", kSecReturnData: true]
        var out: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
           let s = String(data: data, encoding: .utf8) {
            return s
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw RelayError("No randomness") }
        let s = Self.base64url(Data(bytes))
        let add: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: namespace, kSecAttrAccount: "secret",
                                    kSecValueData: Data(s.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw RelayError("Couldn't save the relay secret (\(status))") }
        return s
    }

    /// Must match relayID in signal/relay.go.
    static func id(forSecret secret: String) -> String {
        let digest = SHA256.hash(data: Data("cameramcp-relay-id:\(secret)".utf8))
        return String(base32(Data(digest)).prefix(16))
    }

    static func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// RFC 4648 base32, lower case, unpadded.
    static func base32(_ data: Data) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        var out = "", buffer = 0, bits = 0
        for byte in data {
            buffer = buffer << 8 | Int(byte)
            bits += 8
            while bits >= 5 {
                out.append(alphabet[(buffer >> (bits - 5)) & 31])
                bits -= 5
            }
            buffer &= (1 << bits) - 1
        }
        if bits > 0 { out.append(alphabet[(buffer << (5 - bits)) & 31]) }
        return out
    }

    // MARK: TLS key

    func tlsKey() throws -> SecKey {
        let query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
                                      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecReturnRef: true]
        var out: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let out {
            return out as! SecKey   // swiftlint:disable:this force_cast (CF type)
        }
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag,
                                  kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [CFString: Any],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw RelayError("Couldn't create the TLS key: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return key
    }

    // MARK: Certificate request (PKCS #10)

    /// A CSR for exactly `host`, signed with the TLS key. DER, built by hand: Apple has no API.
    func certificateRequest(host: String) throws -> Data {
        let key = try tlsKey()
        guard let pub = SecKeyCopyPublicKey(key), let point = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              point.count == 65 else { throw RelayError("Unexpected public key") }
        let name = Array(host.utf8)
        let subject = DER.seq(DER.set(DER.seq(DER.oidCommonName + DER.tlv(0x0C, name))))
        let spki = DER.seq(DER.seq(DER.oidECPublicKey + DER.oidP256) + DER.tlv(0x03, [0] + Array(point)))
        let san = DER.seq(DER.oidSubjectAltName + DER.tlv(0x04, DER.seq(DER.tlv(0x82, name))))
        let attributes = DER.tlv(0xA0, DER.seq(DER.oidExtensionRequest + DER.set(DER.seq(san))))
        let info = DER.seq([0x02, 0x01, 0x00] + subject + spki + attributes)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, Data(info) as CFData, &error) as Data? else {
            throw RelayError("Couldn't sign the certificate request: \(error?.takeRetainedValue().localizedDescription ?? "?")")
        }
        return Data(DER.seq(info + DER.seq(DER.oidECDSAWithSHA256) + DER.tlv(0x03, [0] + Array(signature))))
    }

    // MARK: Certificate

    private var defaults: UserDefaults { .standard }
    private var chainKey: String { "\(namespace).chain" }
    private var expiryKey: String { "\(namespace).not-after" }

    var notAfter: Date? {
        let t = defaults.double(forKey: expiryKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    /// Keep a chain the relay returned. The leaf goes in the keychain, where it pairs with the
    /// key to make an identity; the intermediates are public and live in defaults.
    func store(chainPEM: String, notAfter: Date) throws {
        let ders = Self.certificates(fromPEM: chainPEM)
        guard let leafDER = ders.first, let leaf = SecCertificateCreateWithData(nil, leafDER as CFData) else {
            throw RelayError("The relay sent no certificate")
        }
        deleteCertificates()
        let add: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecValueRef: leaf, kSecAttrLabel: namespace,
                                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else { throw RelayError("Couldn't save the certificate (\(status))") }
        defaults.set(ders, forKey: chainKey)
        defaults.set(notAfter.timeIntervalSince1970, forKey: expiryKey)
        guard identity() != nil else { throw RelayError("The certificate doesn't match this phone's key") }
    }

    /// The identity to serve TLS with, and the intermediates to send after it.
    func identity() -> (SecIdentity, [SecCertificate])? {
        guard let ders = defaults.array(forKey: chainKey) as? [Data], let leafDER = ders.first else { return nil }
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let all = out as? [SecIdentity] else { return nil }
        for identity in all {
            var cert: SecCertificate?
            if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
               SecCertificateCopyData(cert) as Data == leafDER {
                return (identity, ders.dropFirst().compactMap { SecCertificateCreateWithData(nil, $0 as CFData) })
            }
        }
        return nil
    }

    private func deleteCertificates() {
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: namespace] as CFDictionary)
        defaults.removeObject(forKey: chainKey)
        defaults.removeObject(forKey: expiryKey)
    }

    /// Forget everything: a new name and key next time.
    func reset() {
        deleteCertificates()
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: tag] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: namespace] as CFDictionary)
    }

    static func certificates(fromPEM pem: String) -> [Data] {
        pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst().compactMap { part in
            guard let end = part.range(of: "-----END CERTIFICATE-----") else { return nil }
            return Data(base64Encoded: String(part[..<end.lowerBound]), options: .ignoreUnknownCharacters)
        }
    }
}

struct RelayError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Just enough DER for a certificate request.
private enum DER {
    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        let n = content.count
        var length: [UInt8]
        if n < 0x80 {
            length = [UInt8(n)]
        } else {
            var bytes: [UInt8] = []
            var v = n
            while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            length = [0x80 | UInt8(bytes.count)] + bytes
        }
        return [tag] + length + content
    }
    static func seq(_ c: [UInt8]) -> [UInt8] { tlv(0x30, c) }
    static func set(_ c: [UInt8]) -> [UInt8] { tlv(0x31, c) }

    static let oidCommonName: [UInt8] = [0x06, 0x03, 0x55, 0x04, 0x03]
    static let oidECPublicKey: [UInt8] = [0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]
    static let oidP256: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    static let oidExtensionRequest: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x09, 0x0E]
    static let oidSubjectAltName: [UInt8] = [0x06, 0x03, 0x55, 0x1D, 0x11]
    static let oidECDSAWithSHA256: [UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]
}
