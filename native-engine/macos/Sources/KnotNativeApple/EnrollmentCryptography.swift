// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import KnotNativeCore

/// One side of the number exchange, so either side can be tested with scripted crypto.
public protocol EnrollmentCryptography: AnyObject, Sendable {
    var message: Data { get }
    func process(_ peer: Data) throws
    func seal(kind: UInt8, plaintext: Data) throws -> Data
    func open(kind: UInt8, sealed: Data) throws -> Data
    func close()
}
extension PairingCryptoSession: EnrollmentCryptography {}
