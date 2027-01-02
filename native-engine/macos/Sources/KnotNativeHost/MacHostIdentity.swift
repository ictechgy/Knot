// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeApple
import KnotNativeCore
import Security

/// The TLS identity viewers pin. Key and certificate live in process memory only:
/// nothing here reads or writes a Keychain, so tests and the live app share one
/// path. `MacHostKeychain` decides whether the encoded form is kept.
///
/// The Security objects are immutable, which makes the unchecked conformance sound.
struct MacHostIdentity: @unchecked Sendable {
    /// Inclusive of the day it is backdated, so the whole span stays under a year.
    static let validityDays = 364
    /// A certificate this close to its end is replaced before sharing starts.
    static let renewalMargin: TimeInterval = 86_400

    let identity: SecIdentity
    let certificateSHA256: String
    let expiresAt: Date
    private let keyBytes: Data
    private let certificateBytes: Data

    /// Creates a fresh P-256 key and a self-signed server certificate for it.
    static func make(now: Date = Date()) throws -> MacHostIdentity {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                          kSecPrivateKeyAttrs: [kSecAttrIsPermanent: false]] as [CFString: Any]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, nil),
              let keyBytes = SecKeyCopyExternalRepresentation(key, nil) as Data? else { throw NativeFailure.trust }
        // Whole seconds, because that is all a certificate can carry.
        let notBefore = Date(timeIntervalSince1970: (now.timeIntervalSince1970 - 86_400).rounded(.down))
        let notAfter = notBefore.addingTimeInterval(Double(validityDays) * 86_400)
        let certificate = try HostCertificate.selfSigned(key: key, notBefore: notBefore, notAfter: notAfter)
        return try MacHostIdentity(keyBytes: keyBytes, certificateBytes: certificate, expiresAt: notAfter)
    }

    /// Restores what `encoded` produced. Throws on anything else.
    init(encoded: Data) throws {
        let stored = try JSONDecoder().decode(Stored.self, from: encoded)
        guard stored.version == 1 else { throw NativeFailure.unsupported }
        try self.init(keyBytes: stored.key, certificateBytes: stored.certificate, expiresAt: stored.expiresAt)
    }

    /// Contains the private key. It belongs in the Keychain and nowhere else.
    func encoded() throws -> Data {
        try JSONEncoder().encode(Stored(version: 1, key: keyBytes, certificate: certificateBytes, expiresAt: expiresAt))
    }

    func needsRenewal(now: Date = Date()) -> Bool { now.addingTimeInterval(Self.renewalMargin) >= expiresAt }

    /// Applies the exact rule a Mac viewer applies, so a certificate that macOS
    /// would refuse is found here rather than by every viewer.
    func satisfiesViewerPolicy() -> Bool {
        var trust: SecTrust?
        guard let certificate = SecCertificateCreateWithData(nil, certificateBytes as CFData),
              SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else { return false }
        return PinnedTLSEvaluator.evaluate(trust, expectedPin: certificateSHA256)
    }

    private struct Stored: Codable { let version: Int, key: Data, certificate: Data, expiresAt: Date }

    private init(keyBytes: Data, certificateBytes: Data, expiresAt: Date) throws {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate,
                          kSecAttrKeySizeInBits: 256] as [CFString: Any]
        guard let key = SecKeyCreateWithData(keyBytes as CFData, attributes as CFDictionary, nil),
              let certificate = SecCertificateCreateWithData(nil, certificateBytes as CFData),
              // Nil when the key does not belong to the certificate.
              let identity = SecIdentityCreate(nil, certificate, key) else { throw NativeFailure.trust }
        self.identity = identity
        certificateSHA256 = SHA256.hash(data: certificateBytes).map { String(format: "%02x", $0) }.joined()
        self.expiresAt = expiresAt; self.keyBytes = keyBytes; self.certificateBytes = certificateBytes
    }
}

/// The one certificate shape this host needs, as X.509 v3 DER.
private enum HostCertificate {
    static func selfSigned(key: SecKey, notBefore: Date, notAfter: Date) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else { throw NativeFailure.trust }
        var serial = Data(count: 16)
        guard serial.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }) == errSecSuccess else {
            throw NativeFailure.trust
        }
        // A DER integer is signed and minimal: keep it positive without a leading zero.
        serial[0] = serial[0] & 0x7f | 0x40

        let signatureAlgorithm = DER.sequence(DER.oid([1, 2, 840, 10045, 4, 3, 2]))  // ecdsa-with-SHA256
        let name = DER.sequence(DER.set(DER.sequence(DER.oid([2, 5, 4, 3]), DER.utf8("knot-native"))))
        let publicKeyInfo = DER.sequence(
            DER.sequence(DER.oid([1, 2, 840, 10045, 2, 1]), DER.oid([1, 2, 840, 10045, 3, 1, 7])),  // P-256
            DER.bits(point, unused: 0))
        let extensions = DER.sequence(
            self.extension([2, 5, 29, 19], critical: true, DER.sequence()),  // not a CA
            self.extension([2, 5, 29, 15], critical: true, DER.bits(Data([0x80]), unused: 7)),  // digitalSignature
            self.extension([2, 5, 29, 37], critical: false, DER.sequence(DER.oid([1, 3, 6, 1, 5, 5, 7, 3, 1]))),  // serverAuth
            self.extension([2, 5, 29, 17], critical: false, DER.sequence(DER.element(0x82, Data("knot-native".utf8)))))
        let body = DER.sequence(
            DER.element(0xa0, DER.element(0x02, Data([2]))),  // v3
            DER.element(0x02, serial), signatureAlgorithm, name,
            DER.sequence(DER.time(notBefore), DER.time(notAfter)),
            name, publicKeyInfo, DER.element(0xa3, extensions))
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, body as CFData, nil) as Data? else {
            throw NativeFailure.trust
        }
        return DER.sequence(body, signatureAlgorithm, DER.bits(signature, unused: 0))
    }

    private static func `extension`(_ id: [UInt64], critical: Bool, _ value: Data) -> Data {
        let flag = critical ? DER.element(0x01, Data([0xff])) : Data()
        return DER.sequence(DER.oid(id), flag, DER.element(0x04, value))
    }
}

private enum DER {
    static func element(_ tag: UInt8, _ content: Data) -> Data {
        var length = Data()
        if content.count < 0x80 { length.append(UInt8(content.count)) }
        else {
            let bytes = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0.drop { $0 == 0 }) }
            length.append(0x80 | UInt8(bytes.count)); length.append(bytes)
        }
        return Data([tag]) + length + content
    }
    static func sequence(_ parts: Data...) -> Data { element(0x30, parts.reduce(Data(), +)) }
    static func set(_ part: Data) -> Data { element(0x31, part) }
    static func utf8(_ text: String) -> Data { element(0x0c, Data(text.utf8)) }
    static func bits(_ bytes: Data, unused: UInt8) -> Data { element(0x03, Data([unused]) + bytes) }
    static func oid(_ arcs: [UInt64]) -> Data {
        var bytes = Data([UInt8(arcs[0] * 40 + arcs[1])])
        for arc in arcs.dropFirst(2) {
            var groups = [UInt8(arc & 0x7f)], rest = arc >> 7
            while rest > 0 { groups.append(UInt8(rest & 0x7f) | 0x80); rest >>= 7 }
            bytes.append(contentsOf: groups.reversed())
        }
        return element(0x06, bytes)
    }
    /// UTCTime through 2049 and GeneralizedTime after, as RFC 5280 requires.
    static func time(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let part = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = part.year!, short = year < 2050
        let rest = [part.month!, part.day!, part.hour!, part.minute!, part.second!].map { String(format: "%02d", $0) }.joined()
        return element(short ? 0x17 : 0x18, Data((String(format: short ? "%02d" : "%04d", short ? year % 100 : year) + rest + "Z").utf8))
    }
}
