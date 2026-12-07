import CryptoKit
import Foundation

/// P-256 ECDH + HKDF-SHA256 + AES-256-GCM chunk encryption matching
/// `packages/settings/src/artifactCrypto.ts` (`termbridge-artifact-v1`).
enum ArtifactCrypto {
  static let info = Data("termbridge-artifact-v1".utf8)

  struct ReceiverSession {
    let publicKeyBase64: String
    let symmetricKey: SymmetricKey
  }

  struct EncryptedChunk: Equatable {
    let ivBase64: String
    let ciphertextBase64: String
    let plainBytes: Int
  }

  enum CryptoFailure: LocalizedError {
    case invalidPublicKey
    case invalidSalt
    case invalidIV
    case invalidCiphertext
    case lengthMismatch

    var errorDescription: String? {
      switch self {
      case .invalidPublicKey: return "Invalid peer public key"
      case .invalidSalt: return "Invalid encryption salt"
      case .invalidIV: return "Invalid encryption IV"
      case .invalidCiphertext: return "Invalid encrypted chunk"
      case .lengthMismatch: return "Decrypted chunk length mismatch"
      }
    }
  }

  static func createReceiver(senderPublicKeyBase64: String, saltBase64: String) throws -> ReceiverSession {
    guard let senderDER = Data(base64Encoded: senderPublicKeyBase64), !senderDER.isEmpty else {
      throw CryptoFailure.invalidPublicKey
    }
    guard let salt = Data(base64Encoded: saltBase64), !salt.isEmpty else {
      throw CryptoFailure.invalidSalt
    }
    let senderKey: P256.KeyAgreement.PublicKey
    do {
      senderKey = try P256.KeyAgreement.PublicKey(derRepresentation: senderDER)
    } catch {
      throw CryptoFailure.invalidPublicKey
    }
    let privateKey = P256.KeyAgreement.PrivateKey()
    let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(with: senderKey)
    let symmetricKey = sharedSecret.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: salt,
      sharedInfo: info,
      outputByteCount: 32
    )
    return ReceiverSession(
      publicKeyBase64: privateKey.publicKey.derRepresentation.base64EncodedString(),
      symmetricKey: symmetricKey
    )
  }

  static func encrypt(
    key: SymmetricKey,
    artifactID: String,
    offset: Int,
    plaintext: Data
  ) throws -> EncryptedChunk {
    let nonce = AES.GCM.Nonce()
    let aad = chunkAAD(artifactID: artifactID, offset: offset, plainBytes: plaintext.count)
    let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
    var combined = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
    combined.append(sealed.ciphertext)
    combined.append(sealed.tag)
    return EncryptedChunk(
      ivBase64: Data(nonce).base64EncodedString(),
      ciphertextBase64: combined.base64EncodedString(),
      plainBytes: plaintext.count
    )
  }

  static func decrypt(
    key: SymmetricKey,
    artifactID: String,
    offset: Int,
    plainBytes: Int,
    ivBase64: String,
    ciphertextBase64: String
  ) throws -> Data {
    guard let ivData = Data(base64Encoded: ivBase64), ivData.count == 12 else {
      throw CryptoFailure.invalidIV
    }
    guard let payload = Data(base64Encoded: ciphertextBase64), payload.count >= 16 else {
      throw CryptoFailure.invalidCiphertext
    }
    let nonce = try AES.GCM.Nonce(data: ivData)
    let cipher = payload.prefix(payload.count - 16)
    let tag = payload.suffix(16)
    let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipher, tag: tag)
    let aad = chunkAAD(artifactID: artifactID, offset: offset, plainBytes: plainBytes)
    let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
    guard plaintext.count == plainBytes else { throw CryptoFailure.lengthMismatch }
    return plaintext
  }

  private static func chunkAAD(artifactID: String, offset: Int, plainBytes: Int) -> Data {
    Data("termbridge-artifact-v1:\(artifactID):\(offset):\(plainBytes)".utf8)
  }
}
