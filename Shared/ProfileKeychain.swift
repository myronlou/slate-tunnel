import Foundation
import Security

enum ProfileKeychain {
    static let profileIDKey = "profileID"

    static func message(for error: Error) -> String? {
        (error as? KeychainError)?.errorDescription
    }

    // Both targets select by ID. Never let an ambiguous list choose a server.
    private static func validateIDs(_ profiles: [ServerProfile]) throws {
        var seen = Set<UUID>()
        for profile in profiles {
            guard seen.insert(profile.id).inserted else { throw KeychainError.invalidData }
        }
    }

    static func decode(_ data: Data) throws -> [ServerProfile] {
        guard let profiles = try? JSONDecoder().decode([ServerProfile].self, from: data) else {
            throw KeychainError.invalidData
        }
        try validateIDs(profiles)
        return profiles
    }

    static func encode(_ profiles: [ServerProfile]) throws -> Data {
        try validateIDs(profiles)
        guard let data = try? JSONEncoder().encode(profiles) else {
            throw KeychainError.invalidData
        }
        return data
    }

    static func read() throws -> [ServerProfile] {
        var query = itemQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw KeychainError.status(status) }
        guard let data = result as? Data else { throw KeychainError.invalidData }
        return try decode(data)
    }

    static func save(_ profiles: [ServerProfile]) throws {
        let query = itemQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: try encode(profiles),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.status(update) }

        let item = query.merging(attributes) { _, value in value }
        let add = SecItemAdd(item as CFDictionary, nil)
        guard add == errSecSuccess else { throw KeychainError.status(add) }
    }

    private static func itemQuery() -> [String: Any] {
        // Both targets list the shared group first, so it is their default group.
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "SlateTunnel.profiles",
            kSecAttrAccount as String: "servers",
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: true
        ]
    }
}

private enum KeychainError: LocalizedError {
    case invalidData, status(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidData:
            "The server list is invalid."
        case .status(errSecMissingEntitlement):
            "This build cannot access the shared Keychain. Check signing for both targets."
        case .status(errSecInteractionNotAllowed):
            "Unlock the device before accessing saved servers."
        case .status(let code):
            "The Keychain could not access saved servers (\(code))."
        }
    }
}

enum TunnelFailure: Int, CustomNSError {
    case missingProfile = 1, keychainUnavailable, serverUnreachable, engineStart, networkSettings
    case busy, cancelled, packetEngineStopped, staleConfiguration

    static let errorDomain = "SlateTunnel.Provider"

    var errorCode: Int { rawValue }

    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: message] }

    var message: String {
        switch self {
        case .missingProfile: "The VPN server profile is missing. Choose a saved server and connect again."
        case .keychainUnavailable: "Unlock the phone and check that both targets share the same Keychain access group."
        case .serverUnreachable: "The server did not accept a TCP connection. Check its address, port, and network availability."
        case .engineStart: "The Shadowsocks engine could not start. Check the server’s encryption method."
        case .networkSettings: "iOS could not apply the tunnel’s network settings."
        case .busy: "The VPN is already starting or connected."
        case .cancelled: "The VPN connection was cancelled."
        case .packetEngineStopped: "The Shadowsocks packet engine stopped unexpectedly."
        case .staleConfiguration: "The VPN settings have changed. Open Slate Tunnel and reconnect to refresh them."
        }
    }
}
