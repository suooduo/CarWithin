import CryptoKit
import Foundation
import Security

enum TianyingTS150CIdentity {
    static func load() throws -> TailingIdentity {
        let app = Bundle.main.bundleIdentifier ?? "com.hanlinzhou.SameDeviceCarPlayPoC"
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrApplicationTag as String: Data((app + ".tianying.ts150c.identity.v1").utf8)
        ]
        var lookup = query
        lookup[kSecReturnRef as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &item)
        if status == errSecSuccess {
            guard let item, CFGetTypeID(item) == SecKeyGetTypeID() else {
                throw TailingError.protocolFailure("天鹰本机身份存储损坏")
            }
            return try identity(item as! SecKey)
        }
        guard status == errSecItemNotFound else { throw TailingError.system("读取天鹰本机身份", status) }

        let key = try generateKey()
        var save = query
        save[kSecValueRef as String] = key
        save[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let saved = SecItemAdd(save as CFDictionary, nil)
        if saved == errSecDuplicateItem { return try load() }
        guard saved == errSecSuccess else { throw TailingError.system("保存天鹰本机身份", saved) }
        return try identity(key)
    }

    static func generateKey() throws -> SecKey {
        // The Android Carman RSAUtil generates its own 1024-bit pair for this legacy wire field.
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024
        ] as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() }
            throw TailingError.protocolFailure("无法创建天鹰本机身份")
        }
        return key
    }

    private static func identity(_ key: SecKey) throws -> TailingIdentity {
        let publicKey = try TailingIdentity(key: key, phoneID: "").publicKey()
        var bytes = Array(SHA256.hash(data: publicKey).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                             bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return TailingIdentity(key: key, phoneID: id.uuidString)
    }
}
