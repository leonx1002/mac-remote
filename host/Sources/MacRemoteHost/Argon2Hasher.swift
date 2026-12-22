import Foundation
import CArgon2
import Security

enum Argon2Hasher {
    static let defaultTimeCost: UInt32 = 3
    static let defaultMemoryKiB: UInt32 = 65_536 // 64 MiB
    static let defaultParallelism: UInt32 = 1
    static let defaultSaltLen = 16
    static let defaultHashLen = 32

    static func hashPassword(_ password: String) -> String? {
        guard !password.isEmpty else { return nil }
        var salt = [UInt8](repeating: 0, count: defaultSaltLen)
        guard SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) == errSecSuccess else {
            return nil
        }

        let pwdBytes = Array(password.utf8)
        let encodedLen = Int(argon2_encodedlen(
            defaultTimeCost,
            defaultMemoryKiB,
            defaultParallelism,
            UInt32(defaultSaltLen),
            UInt32(defaultHashLen),
            Argon2_id
        ))
        var out = [CChar](repeating: 0, count: max(128, encodedLen + 16))
        let rc = pwdBytes.withUnsafeBytes { pwdPtr in
            salt.withUnsafeBytes { saltPtr in
                argon2id_hash_encoded(
                    defaultTimeCost,
                    defaultMemoryKiB,
                    defaultParallelism,
                    pwdPtr.baseAddress,
                    pwdBytes.count,
                    saltPtr.baseAddress,
                    salt.count,
                    defaultHashLen,
                    &out,
                    out.count
                )
            }
        }
        guard rc == ARGON2_OK.rawValue else { return nil }
        return String(cString: out)
    }

    static func verify(password: String, encodedHash: String) -> Bool {
        guard !password.isEmpty, encodedHash.hasPrefix("$argon2id$") else { return false }
        let pwdBytes = Array(password.utf8)
        return encodedHash.withCString { hashPtr in
            pwdBytes.withUnsafeBytes { pwdPtr in
                argon2id_verify(hashPtr, pwdPtr.baseAddress, pwdBytes.count) == ARGON2_OK.rawValue
            }
        }
    }
}
