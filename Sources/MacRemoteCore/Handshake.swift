import CryptoKit
import Foundation
import Security

/// Direction-specific record keys and the authenticated handshake summary.
public struct PeerKeys {

  /// Main-to-secondary AES-GCM key.
  public let m2s: Data

  /// Secondary-to-main AES-GCM key.
  public let s2m: Data

  /// SHA-256 digest of the ordered Hello transcript.
  public let transcript: Data

  /// Six-digit short authentication string for user comparison.
  public let sas: String
}

/// Creates Hello messages and derives authenticated session keys.
public final class HandshakeIdentity {

  /// Static Curve25519 private identity key.
  public let staticPrivate: Curve25519.KeyAgreement.PrivateKey

  /// Creates an identity, optionally from an existing Curve25519 private key.
  public init(privateKey: Curve25519.KeyAgreement.PrivateKey = .init()) {
    self.staticPrivate = privateKey
  }

  /// Returns the static Curve25519 public key bytes.
  public var publicKey: Data { staticPrivate.publicKey.rawRepresentation }

  /// Makes a Hello and its ephemeral private key for one connection.
  public func makeHello() throws -> (Hello, Curve25519.KeyAgreement.PrivateKey) {
    let ephemeral = Curve25519.KeyAgreement.PrivateKey()
    let h = try Hello(
      staticKey: publicKey, ephemeralKey: ephemeral.publicKey.rawRepresentation,
      nonce: secureRandom32())
    return (h, ephemeral)
  }

  /// Derives directional keys and the six-digit SAS for the supplied peer Hello.
  public func derive(
    local: Hello, localEphemeral: Curve25519.KeyAgreement.PrivateKey, remote: Hello, role: String
  ) throws -> PeerKeys {
    try remote.validateVersion()
    guard role == "main" || role == "secondary" else {
      throw RemoteError.authenticationFailed
    }
    let main = role == "main" ? local.encoded() : remote.encoded()
    let secondary = role == "secondary" ? local.encoded() : remote.encoded()
    var t = Data("macRemote v1".utf8)
    t.append(main)
    t.append(secondary)
    let transcript = Data(SHA256.hash(data: t))
    let remoteStatic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote.staticKey)
    let remoteEph = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote.ephemeralKey)
    let ee = try localEphemeral.sharedSecretFromKeyAgreement(with: remoteEph)
    let ss = try staticPrivate.sharedSecretFromKeyAgreement(with: remoteStatic)
    var ikm = Data()
    ee.withUnsafeBytes { bytes in
      ikm.append(contentsOf: bytes)
    }
    ss.withUnsafeBytes { bytes in
      ikm.append(contentsOf: bytes)
    }
    func expand(_ info: String) -> Data {
      let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: ikm),
        salt: transcript,
        info: Data(info.utf8),
        outputByteCount: 32)
      return key.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
    }
    var sd = Data("macRemote SAS".utf8)
    sd.append(transcript)
    let digest = Data(SHA256.hash(data: sd))
    let n = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 1_000_000
    return PeerKeys(
      m2s: expand("m2s"), s2m: expand("s2m"), transcript: transcript, sas: String(format: "%06u", n)
    )
  }
}

private func secureRandom32() throws -> Data {
  var d = Data(count: 32)
  let status = d.withUnsafeMutableBytes {
    SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!)
  }
  guard status == errSecSuccess else { throw RemoteError.authenticationFailed }
  return d
}
