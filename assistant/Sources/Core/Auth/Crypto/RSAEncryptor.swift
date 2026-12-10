import Foundation
import Security

/// RSA PKCS#1 v1.5 public-key encryption used by the SZU Library IC portal
/// (`GET /ic-web/login/publicKey` → `{ publicKey, nonceStr }`, encrypted via JSEncrypt).
///
/// The portal serves a base64 **X.509 SubjectPublicKeyInfo** blob, while `SecKeyCreateWithData`
/// expects a **PKCS#1 RSAPublicKey** blob, so the DER wrapper is stripped first.
enum RSAEncryptor {
    enum RSAError: Error {
        case invalidBase64
        case invalidDER
        case keyCreationFailed(Error?)
        case encryptionFailed(Error?)
        case unsupported
    }

    static func encryptPKCS1Base64(_ plaintext: String, spkiBase64: String) throws -> String {
        let key = try publicKey(fromSPKIBase64: spkiBase64)
        let plainData = Data(plaintext.utf8)
        var error: Unmanaged<CFError>?
        guard let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, plainData as CFData, &error) else {
            throw RSAError.encryptionFailed(error?.takeRetainedValue() as Error?)
        }
        return (cipher as Data).base64EncodedString()
    }

    static func publicKey(fromSPKIBase64 spkiBase64: String) throws -> SecKey {
        let trimmed = spkiBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let der = Data(base64Encoded: trimmed) else {
            throw RSAError.invalidBase64
        }
        let pkcs1 = try extractPKCS1(fromSPKI: der)
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, &error) else {
            throw RSAError.keyCreationFailed(error?.takeRetainedValue() as Error?)
        }
        return key
    }

    /// Walks `SEQUENCE { SEQUENCE { OID, NULL }, BIT STRING { 0x00, RSAPublicKey } }`
    /// and returns the inner DER of `RSAPublicKey`.
    static func extractPKCS1(fromSPKI der: Data) throws -> Data {
        var cursor = DERReader(data: der)
        let outer = try cursor.readSequence()
        var inner = DERReader(data: outer)
        _ = try inner.readElement()          // AlgorithmIdentifier SEQUENCE (contents)
        let bitString = try inner.readElement(withTag: 0x03)
        guard bitString.first == 0x00 else {
            throw RSAError.invalidDER
        }
        let pkcs1 = bitString.dropFirst()
        guard !pkcs1.isEmpty else { throw RSAError.invalidDER }
        return Data(pkcs1)
    }

    struct DERReader {
        private let bytes: [UInt8]
        private var offset: Int = 0

        init(data: Data) {
            self.bytes = Array(data)
        }

        var isAtEnd: Bool { offset >= bytes.count }

        mutating func readElement() throws -> [UInt8] {
            guard offset + 2 <= bytes.count else { throw RSAError.invalidDER }
            let tag = bytes[offset]
            offset += 1
            let lengthByte = bytes[offset]
            offset += 1
            var length = 0
            if lengthByte & 0x80 == 0 {
                length = Int(lengthByte)
            } else {
                let byteCount = Int(lengthByte & 0x7F)
                guard byteCount > 0, byteCount <= 4, offset + byteCount <= bytes.count else {
                    throw RSAError.invalidDER
                }
                for _ in 0..<byteCount {
                    length = (length << 8) | Int(bytes[offset])
                    offset += 1
                }
            }
            guard offset + length <= bytes.count else { throw RSAError.invalidDER }
            let payload = Array(bytes[offset..<(offset + length)])
            offset += length
            _ = tag
            return payload
        }

        mutating func readElement(withTag expected: UInt8) throws -> [UInt8] {
            guard offset < bytes.count, bytes[offset] == expected else { throw RSAError.invalidDER }
            return try readElement()
        }

        mutating func readSequence() throws -> Data {
            Data(try readElement(withTag: 0x30))
        }
    }
}
