import Darwin
import Foundation

enum ShadowsocksCipher: String, Codable, CaseIterable, Identifiable {
    case chacha20 = "chacha20-ietf-poly1305"
    case aes128 = "aes-128-gcm"
    case aes192 = "aes-192-gcm"
    case aes256 = "aes-256-gcm"

    var id: Self { self }

    var title: String {
        switch self {
        case .chacha20: "ChaCha20-IETF-Poly1305"
        case .aes128: "AES-128-GCM"
        case .aes192: "AES-192-GCM"
        case .aes256: "AES-256-GCM"
        }
    }
}

struct ServerProfile: Codable, Equatable, Identifiable {
    let id: UUID
    let name: String
    let host: String
    let port: UInt16
    let cipher: ShadowsocksCipher
    let password: String

    var endpoint: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            id: fields.decode(UUID.self, forKey: .id),
            name: fields.decode(String.self, forKey: .name),
            host: fields.decode(String.self, forKey: .host),
            port: String(fields.decode(UInt16.self, forKey: .port)),
            cipher: fields.decode(ShadowsocksCipher.self, forKey: .cipher),
            password: fields.decode(String.self, forKey: .password)
        )
    }

    init(id: UUID = UUID(), name: String, host: String, port: String, cipher: ShadowsocksCipher, password: String) throws {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let bareHost = normalizedHost.hasPrefix("[") && normalizedHost.hasSuffix("]")
            ? String(normalizedHost.dropFirst().dropLast())
            : normalizedHost
        guard Self.validHost(bareHost), !normalizedHost.hasPrefix("[") || bareHost.contains(":") else {
            throw ProfileError.invalidHost
        }
        let normalizedPort = port.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedPort.utf8.allSatisfy({ (48...57).contains($0) }),
              let portNumber = UInt16(normalizedPort), portNumber > 0 else {
            throw ProfileError.invalidPort
        }
        guard !password.isEmpty, !password.utf8.contains(0) else { throw ProfileError.invalidPassword }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.id = id
        self.name = label.isEmpty ? bareHost : label
        self.host = bareHost
        self.port = portNumber
        self.cipher = cipher
        self.password = password
    }

    private static func validHost(_ host: String) -> Bool {
        guard !host.isEmpty, !host.utf8.contains(0) else { return false }
        if host.contains(":") {
            var address = in6_addr()
            return inet_pton(AF_INET6, host, &address) == 1
        }
        // Numeric, dotted input must be a complete IPv4 literal. Do not
        // interpret a typo or a shortened numeric address as a DNS name.
        if host.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) {
            let octets = host.split(separator: ".", omittingEmptySubsequences: false)
            return octets.count == 4 && octets.allSatisfy { part in
                (part.count == 1 || part.first != "0") && UInt8(part) != nil
            }
        }
        let domain = host.hasSuffix(".") ? host.dropLast() : host[...]
        guard domain.utf8.count <= 253 else { return false }
        return domain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            let bytes = label.utf8
            return (1...63).contains(bytes.count)
                && bytes.first != 45 && bytes.last != 45
                && bytes.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }
}

enum ProfileError: LocalizedError {
    case invalidHost, invalidPort, invalidPassword, invalidLink, invalidEncoding
    case unsupportedCipher, unsupportedOptions, dynamicLink

    var errorDescription: String? {
        switch self {
        case .invalidHost: "Enter a hostname or an IPv4 or IPv6 address."
        case .invalidPort: "Enter a port from 1 to 65535."
        case .invalidPassword: "Enter a valid Shadowsocks password."
        case .invalidLink: "Enter a complete Shadowsocks link beginning with ss://."
        case .invalidEncoding: "The Shadowsocks link contains invalid encoded text."
        case .unsupportedCipher: "This server uses an unsupported cipher. Choose an AES-GCM or ChaCha20-IETF-Poly1305 server."
        case .unsupportedOptions: "This link contains unsupported plugin or transport settings."
        case .dynamicLink: "Use a static ss:// access key from your server provider."
        }
    }
}

enum ShadowsocksLink {
    static func parse(_ input: String) throws -> ServerProfile {
        guard input.utf8.count <= 16 * 1024 else { throw ProfileError.invalidLink }
        let link = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if link.lowercased().hasPrefix("ssconf://") { throw ProfileError.dynamicLink }
        guard link.lowercased().hasPrefix("ss://") else { throw ProfileError.invalidLink }

        let fragment = link.dropFirst(5).split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let name = try fragment.count == 2 ? decodePercent(fragment[1]) : ""
        let query = fragment[0].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        if query.count == 2 { try validateOptions(query[1]) }
        var authority = String(query[0])
        if authority.hasSuffix("/") { authority.removeLast() }
        let isLegacy = !authority.contains("@")
        if isLegacy {
            authority = try decodeBase64(decodePercent(authority))
        }

        guard let separator = authority.lastIndex(of: "@") else { throw ProfileError.invalidLink }
        let userInfo = authority[..<separator]
        let method: String
        let password: String
        if !isLegacy, let colon = userInfo.firstIndex(of: ":") {
            method = try decodePercent(userInfo[..<colon])
            password = try decodePercent(userInfo[userInfo.index(after: colon)...])
        } else {
            let credentials = try isLegacy ? String(userInfo) : decodeBase64(decodePercent(userInfo))
            let fields = credentials.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw ProfileError.invalidLink }
            method = String(fields[0])
            password = String(fields[1])
        }

        guard let cipher = ShadowsocksCipher(rawValue: method.lowercased()) else {
            throw ProfileError.unsupportedCipher
        }

        let endpoint = authority[authority.index(after: separator)...]
        guard let colon = endpoint.lastIndex(of: ":") else { throw ProfileError.invalidPort }
        let host = try decodePercent(endpoint[..<colon])
        guard host == host.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.contains(":") || (host.hasPrefix("[") && host.hasSuffix("]")) else {
            throw ProfileError.invalidHost
        }
        return try ServerProfile(
            name: name, host: host, port: String(endpoint[endpoint.index(after: colon)...]),
            cipher: cipher, password: password
        )
    }

    private static func validateOptions(_ query: Substring) throws {
        for item in query.split(separator: "&") {
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = try decodePercent(pair[0])
            let value = try pair.count == 2 ? decodePercent(pair[1]) : ""
            guard (key == "outline" && value == "1") || (key == "plugin" && value.isEmpty) else {
                throw ProfileError.unsupportedOptions
            }
        }
    }

    private static func decodePercent(_ value: some StringProtocol) throws -> String {
        guard let decoded = value.removingPercentEncoding else { throw ProfileError.invalidEncoding }
        return decoded
    }

    private static func decodeBase64(_ value: String) throws -> String {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.utf8.count % 4
        if let padding = base64.firstIndex(of: "=") {
            let suffix = base64[padding...]
            guard remainder == 0, suffix == "=" || suffix == "==" else { throw ProfileError.invalidEncoding }
        } else if remainder != 0 {
            guard remainder != 1 else { throw ProfileError.invalidEncoding }
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .utf8) else {
            throw ProfileError.invalidEncoding
        }
        return decoded
    }
}
