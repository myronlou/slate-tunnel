import Foundation

@main
struct ProfileSmoke {
    @MainActor static func main() throws {
        let userInfo = base64URL("chacha20-ietf-poly1305:p@ss:word")
        let outline = try ShadowsocksLink.parse(" ss://\(userInfo)@vpn.example:443/?outline=1#Toronto%20Server\n")
        precondition(outline.name == "Toronto Server" && outline.endpoint == "vpn.example:443")
        precondition(outline.cipher == .chacha20 && outline.password == "p@ss:word")

        let legacy = Data("aes-256-gcm:my:@password@[2001:db8::2]:65535".utf8).base64EncodedString()
        let v6 = try ShadowsocksLink.parse("ss://\(legacy)#IPv6")
        precondition(v6.endpoint == "[2001:db8::2]:65535" && v6.password == "my:@password")

        let plain = try ShadowsocksLink.parse("ss://aes-128-gcm:space%20and%2Bplus@127.0.0.1:1")
        precondition(plain.name == "127.0.0.1" && plain.password == "space and+plus")

        let padded = Data("aes-192-gcm:y".utf8).base64EncodedString()
        let sip = try ShadowsocksLink.parse("ss://\(padded.replacingOccurrences(of: "=", with: "%3D"))@a.example:8388")
        precondition(sip.cipher == .aes192 && sip.port == 8388)

        let manual = try ServerProfile(name: " ", host: " [2001:db8::1] ", port: " 8388 ", cipher: .aes256, password: " x ")
        precondition(manual.endpoint == "[2001:db8::1]:8388" && manual.password == " x ")

        let encoded = try JSONEncoder().encode([v6, manual])
        let decoded = try JSONDecoder().decode([ServerProfile].self, from: encoded)
        precondition(decoded == [v6, manual])

        let legacyWithSlash = try ShadowsocksLink.parse("ss://\(legacy)/?outline=1#IPv6")
        precondition(legacyWithSlash.endpoint == v6.endpoint && legacyWithSlash.password == v6.password)
        let escaped = try ShadowsocksLink.parse("ss://aes-128-gcm:p%40ss%3A%2F%3F%23@edge.example.:8388")
        precondition(escaped.password == "p@ss:/?#" && escaped.host == "edge.example.")
        let numeric = try ShadowsocksLink.parse("ss://aes-256-gcm:test@192.0.2.1:65535")
        precondition(numeric.host == "192.0.2.1")
        // Persisted profiles still require a valid endpoint.
        let invalidRecord = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: "2001:db8::1", with: "300.1.1.1")
        do {
            _ = try JSONDecoder().decode([ServerProfile].self, from: Data(invalidRecord.utf8))
            preconditionFailure("Invalid saved profile was accepted")
        } catch ProfileError.invalidHost { }

        expect(.invalidLink, when: "https://example.com")
        expect(.invalidLink, when: "ss://")
        expect(.invalidEncoding, when: "ss://%%%")
        expect(.invalidEncoding, when: "ss://aes-128-gcm:abc@example.com:443#%XX")
        expect(.unsupportedCipher, when: "ss://2022-blake3-aes-128-gcm:key@example.com:443")
        expect(.unsupportedOptions, when: "ss://aes-128-gcm:abc@example.com:443/?plugin=v2ray-plugin")
        expect(.unsupportedOptions, when: "ss://aes-128-gcm:abc@example.com:443/?prefix=abc")
        expect(.dynamicLink, when: "ssconf://example.com/key")
        expect(.invalidPort, when: "ss://aes-128-gcm:abc@example.com:65536")
        expect(.invalidPort, when: "ss://aes-128-gcm:abc@example.com:0")
        expect(.invalidHost, when: "ss://aes-128-gcm:abc@2001:db8::2:443")
        expect(.invalidHost, when: "ss://aes-128-gcm:abc@[example.com]:443")
        for invalid in ["999.1.2.3", "127.1", "001.2.3.4", "127.0.0.1.", ".", "a..b", "bad%00.example", "bad-.example", "%20example.com"] {
            expect(.invalidHost, when: "ss://aes-128-gcm:abc@\(invalid):443")
        }
        expect(.unsupportedCipher, when: "ss://aes-128-gcm%3Atypo:abc@example.com:443")
        expect(.invalidEncoding, when: "ss://\(userInfo)====@example.com:443")
        expect(.invalidLink, when: "ss://" + String(repeating: "a", count: 20_000))
        expect(.invalidPassword, when: "ss://aes-128-gcm:@example.com:443")
        expect(.invalidPassword, when: "ss://aes-128-gcm:%00@example.com:443")
        try checkProfileInputs()
        checkTransitions()
        try KeychainChecks.run()
        try ConfigurationChecks.run()
        PacketBatchChecks.run()
        print("Shadowsocks profile, Keychain format, VPN settings, state and packet checks passed.")
    }

    private static func checkProfileInputs() throws {
        expect(.invalidLink, when: "ss://aes-128-gcm:p@ss@edge.example:443")
        expect(.invalidLink, when: "ss://aes-128-gcm:p/ss@edge.example:443")
        let base64 = Data("aes-128-gcm:ab?".utf8).base64EncodedString()
        let withSlash = try ShadowsocksLink.parse("ss://\(base64)@edge.example:443")
        precondition(base64.contains("/") && withSlash.password == "ab?")

        let prefix = "ss://aes-256-gcm:test@edge.example:443#"
        for suffix in ["A%0AB", "A%00B", "%E2%80%AEName", "A%E2%80%A8B", "%E2%81%A6Name"] {
            let imported = try ShadowsocksLink.parse(prefix + suffix)
            precondition(imported.name == imported.host)
        }
        let unicodeName = "東京 👩🏽‍💻 القاهرة"
        let profile = try ShadowsocksLink.parse(prefix + unicodeName)
        precondition(profile.name == unicodeName)
        let oversizedName = String(repeating: "é", count: ServerProfile.maxNameBytes / 2 + 1)
        for name in ["a\tb", "a\u{85}b", "a\u{2029}b", "a\u{200e}b", oversizedName] {
            let manual = try ServerProfile(name: name, host: profile.host, port: "443", cipher: .aes256, password: "test")
            precondition(manual.name == manual.host)
        }

        let limit = String(repeating: "é", count: ServerProfile.maxPasswordBytes / 2)
        let full = try ServerProfile(name: "", host: profile.host, port: "443", cipher: .aes256, password: limit)
        precondition(full.password == limit)
        do {
            _ = try ServerProfile(name: "", host: profile.host, port: "443", cipher: .aes256, password: limit + "x")
            preconditionFailure("Oversized manual password was accepted")
        } catch ProfileError.invalidPassword { }

        // A previous app release accepted longer manual passwords and arbitrary labels.
        var oldRecord = try JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as! [String: Any]
        oldRecord["password"] = limit + "x"
        oldRecord["name"] = "old\u{202e}name"
        let data = try JSONSerialization.data(withJSONObject: [oldRecord])
        let stored = try JSONDecoder().decode([ServerProfile].self, from: data)[0]
        precondition(stored.name == stored.host && stored.password == limit + "x")
    }

    @MainActor private static func checkTransitions() {
        typealias Request = VPNModel.ControlRequest
        let starting = Request.start(sawConnecting: false)
        precondition(starting.response(to: .disconnected, notified: false) == .wait)
        precondition(starting.response(to: .disconnected, notified: true) == .complete)
        precondition(starting.response(to: .connecting, notified: true) == .connecting)
        precondition(starting.response(to: .connected, notified: false) == .complete)
        let inProgress = Request.start(sawConnecting: true)
        precondition(inProgress.response(to: .disconnected, notified: false) == .complete)
        precondition(inProgress.response(to: .reconnecting, notified: true) == .complete)

        // Cancel can arrive before iOS acknowledges that the start was queued.
        let cancel = Request.stop(waitingForStart: true)
        precondition(cancel.response(to: .disconnected, notified: false) == .wait)
        precondition(cancel.response(to: .disconnected, notified: true) == .complete)
        precondition(cancel.response(to: .connecting, notified: true) == .stopAgain)
        precondition(cancel.response(to: .connected, notified: true) == .stopAgain)
        let stopping = Request.stop(waitingForStart: false)
        precondition(stopping.response(to: .connecting, notified: true) == .wait)
        precondition(stopping.response(to: .disconnecting, notified: true) == .wait)
        precondition(stopping.response(to: .disconnected, notified: true) == .complete)

        let first = UUID(), second = UUID()
        precondition(VPNModel.Status.disconnected.displayedID(selected: first, active: second) == first)
        precondition(VPNModel.Status.connected.displayedID(selected: first, active: second) == second)
        precondition(VPNModel.Status.connected.displayedID(selected: first, active: nil) == nil)
    }

    private static func base64URL(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func expect(_ expected: ProfileError, when link: String) {
        do {
            _ = try ShadowsocksLink.parse(link)
            preconditionFailure("Expected a profile error.")
        } catch {
            precondition(error as? ProfileError == expected, "Received the wrong profile error.")
        }
    }
}
