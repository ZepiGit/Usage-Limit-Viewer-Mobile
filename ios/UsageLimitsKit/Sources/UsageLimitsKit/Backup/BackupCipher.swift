import Foundation
#if canImport(CryptoKit) && canImport(CommonCrypto)
import CommonCrypto
import CryptoKit
#endif

extension BackupArchive {
    // Version 1 fixes the KDF cost; an imported file cannot request arbitrary CPU work.
    private static let header = Data("UsageLimits/iOS/1\n".utf8)
    private static let saltSize = 16
    private static let maximumPayload = 1_048_576
    public static let maximumFileSize = maximumPayload + header.count + saltSize + 12 + 16

    public static func validPassword(_ password: String) -> Bool {
        (12...256).contains(password.utf8.count) && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func encrypted(password: String) throws -> Data {
        guard Self.validPassword(password) else { throw BackupError.invalid }
        #if canImport(CryptoKit) && canImport(CommonCrypto)
        let payload = try encoded()
        guard payload.count <= Self.maximumPayload else { throw BackupError.invalid }
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let key = try Self.key(password: password, salt: salt)
        let prefix = Self.header + salt
        let box = try AES.GCM.seal(payload, using: key, authenticating: prefix)
        guard let combined = box.combined else { throw BackupError.encryptionUnavailable }
        return prefix + combined
        #else
        throw BackupError.encryptionUnavailable
        #endif
    }

    public static func open(_ file: Data, password: String) throws -> BackupArchive {
        let prefixSize = header.count + saltSize
        guard validPassword(password), file.count > prefixSize + 12 + 16,
              file.count <= maximumFileSize, file.starts(with: header) else { throw BackupError.invalid }
        #if canImport(CryptoKit) && canImport(CommonCrypto)
        let prefix = file.prefix(prefixSize)
        let key = try key(password: password, salt: prefix.suffix(saltSize))
        let box = try AES.GCM.SealedBox(combined: file.dropFirst(prefixSize))
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: key, authenticating: prefix)
        } catch CryptoKitError.authenticationFailure {
            throw BackupError.authenticationFailed
        }
        return try decode(plaintext)
        #else
        throw BackupError.encryptionUnavailable
        #endif
    }

    #if canImport(CryptoKit) && canImport(CommonCrypto)
    private static func key(password: String, salt: Data) throws -> SymmetricKey {
        var derived = Data(count: 32)
        defer { derived.resetBytes(in: 0..<32) }
        let status = password.withCString { bytes in
            salt.withUnsafeBytes { saltBytes in
                derived.withUnsafeMutableBytes { keyBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), bytes, password.utf8.count,
                        saltBytes.bindMemory(to: UInt8.self).baseAddress, saltSize,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                        keyBytes.bindMemory(to: UInt8.self).baseAddress, 32)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError.encryptionUnavailable }
        return SymmetricKey(data: derived)
    }
    #endif
}
