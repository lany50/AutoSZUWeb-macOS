import CommonCrypto
import Foundation

/// AES-128-CBC + PKCS#7 + Base64, matching the CryptoJS helper shipped by
/// `authserver.szu.edu.cn/authserver/cusSzuTheme/static/common/encrypt.js`.
///
/// Verified against the official page source:
/// ```js
/// function getAesString(n, f, c) {
///   f = CryptoJS.enc.Utf8.parse(f); c = CryptoJS.enc.Utf8.parse(c);
///   return CryptoJS.AES.encrypt(n, f, { iv: c, mode: CBC, padding: Pkcs7 }).toString();
/// }
/// ```
enum AESCBCCipher {
    enum CipherError: Error {
        case invalidKeyLength
        case invalidIVLength
        case cryptFailed(Int32)
        case encodingFailed
    }

    static func encryptBase64(plaintext: String, key: String, iv: String) throws -> String {
        let keyBytes = Array(key.utf8)
        let ivBytes = Array(iv.utf8)
        guard keyBytes.count == kCCKeySizeAES128 || keyBytes.count == kCCKeySizeAES192 || keyBytes.count == kCCKeySizeAES256 else {
            throw CipherError.invalidKeyLength
        }
        guard ivBytes.count == kCCBlockSizeAES128 else {
            throw CipherError.invalidIVLength
        }
        let input = Array(plaintext.utf8)
        let bufferLength = input.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: bufferLength)
        var moved = 0

        let status = keyBytes.withUnsafeBytes { keyPtr in
            ivBytes.withUnsafeBytes { ivPtr in
                input.withUnsafeBytes { dataPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, keyBytes.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress, input.count,
                        &output, bufferLength,
                        &moved
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw CipherError.cryptFailed(status)
        }
        return Data(output.prefix(moved)).base64EncodedString()
    }

    static func decryptBase64(ciphertextBase64: String, key: String, iv: String) throws -> String {
        guard let data = Data(base64Encoded: ciphertextBase64) else {
            throw CipherError.encodingFailed
        }
        let keyBytes = Array(key.utf8)
        let ivBytes = Array(iv.utf8)
        guard keyBytes.count == kCCKeySizeAES128 || keyBytes.count == kCCKeySizeAES192 || keyBytes.count == kCCKeySizeAES256 else {
            throw CipherError.invalidKeyLength
        }
        guard ivBytes.count == kCCBlockSizeAES128 else {
            throw CipherError.invalidIVLength
        }
        let input = Array(data)
        var output = [UInt8](repeating: 0, count: input.count + kCCBlockSizeAES128)
        var moved = 0

        let status = keyBytes.withUnsafeBytes { keyPtr in
            ivBytes.withUnsafeBytes { ivPtr in
                input.withUnsafeBytes { dataPtr in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, keyBytes.count,
                        ivPtr.baseAddress,
                        dataPtr.baseAddress, input.count,
                        &output, output.count,
                        &moved
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw CipherError.cryptFailed(status)
        }
        guard let text = String(bytes: output.prefix(moved), encoding: .utf8) else {
            throw CipherError.encodingFailed
        }
        return text
    }
}
