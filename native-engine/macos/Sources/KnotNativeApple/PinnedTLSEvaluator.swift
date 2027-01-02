// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Foundation
import KnotNativeCore
import Security

/// The one certificate rule: viewers apply it to a host, and a Mac host applies it
/// to its own certificate before offering it.
public enum PinnedTLSEvaluator {
    /// Exact leaf DER pin plus OS validity, server purpose and DNS verification.
    /// No ambient trust anchors, revocation/network fetch or persisted trust.
    public static func evaluate(_ trust: SecTrust, expectedPin: String) -> Bool {
        verificationFailure(trust, expectedPin: expectedPin) == nil
    }

    /// A matching pin does not override macOS's certificate policy. Keep that
    /// rejection distinct from an identity change; no private trust-result keys
    /// or raw OS diagnostics are used to decide the user-facing recovery path.
    public static func verificationFailure(_ trust: SecTrust, expectedPin: String) -> NativeFailure? {
        // Policy replacement must precede the offline option: the latter lives
        // in those policy options. Copying the chain can itself evaluate trust.
        guard SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, "knot-native" as CFString)) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess else { return .certificatePolicy }
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return .certificatePolicy }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        guard digest == expectedPin else { return .certificatePinMismatch }
        guard SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return .certificatePolicy }
        return SecTrustEvaluateWithError(trust, nil) ? nil : .certificatePolicy
    }
}
