import Foundation

/// Reimplementation of `encryptPassword()` from the official SZU CAS asset
/// `https://authserver.szu.edu.cn/authserver/cusSzuTheme/static/common/encrypt.js`.
///
/// ```js
/// var $aes_chars = "ABCDEFGHJKMNPQRSTWXYZabcdefhijkmnprstwxyz2345678";
/// function randomString(n) { ... 从 $aes_chars 随机取 n 个字符 ... }
/// function encryptAES(n, f) { return f ? getAesString(randomString(64) + n, f, randomString(16)) : n; }
/// function encryptPassword(n, f) { try { return encryptAES(n, f) } catch(c) {} return n }
/// ```
///
/// The 64-character random prefix and the 16-character random IV are what stop the
/// official server from accepting a pre-computed digest, so they must be reproduced exactly.
enum CASPasswordCipher {
    static let saltAlphabet: [Character] = Array("ABCDEFGHJKMNPQRSTWXYZabcdefhijkmnprstwxyz2345678")

    static func randomString(length: Int, using generator: inout some RandomNumberGenerator) -> String {
        var result = ""
        result.reserveCapacity(length)
        for _ in 0..<length {
            let index = Int.random(in: 0..<saltAlphabet.count, using: &generator)
            result.append(saltAlphabet[index])
        }
        return result
    }

    static func randomString(length: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return randomString(length: length, using: &generator)
    }

    /// Full `encryptPassword` reproduction. Returns the plaintext unchanged when the
    /// page provides no salt (mirrors the official JS fallback branch).
    static func encrypt(password: String, salt: String) -> String {
        guard !salt.isEmpty else { return password }
        let payload = randomString(length: 64) + password
        let iv = randomString(length: 16)
        do {
            return try AESCBCCipher.encryptBase64(plaintext: payload, key: salt, iv: iv)
        } catch {
            return password
        }
    }

    /// Deterministic variant used by tests to prove our AES layer matches CryptoJS.
    static func encrypt(password: String, salt: String, prefix: String, iv: String) throws -> String {
        try AESCBCCipher.encryptBase64(plaintext: prefix + password, key: salt, iv: iv)
    }
}
