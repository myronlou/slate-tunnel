import Foundation

// Exercise the shared record format without touching a real Keychain.
enum KeychainChecks {
    static func run() throws {
        let first = try ServerProfile(name: "A", host: "a.example", port: "443", cipher: .aes256, password: "sample")
        let second = try ServerProfile(name: "B", host: "b.example", port: "443", cipher: .aes128, password: "sample")
        let duplicate = try ServerProfile(id: first.id, name: "B", host: "b.example", port: "443",
                                          cipher: .aes128, password: "sample")
        for profiles in [[], [first, second]] {
            let decoded = try ProfileKeychain.decode(ProfileKeychain.encode(profiles))
            precondition(decoded == profiles)
        }

        let ambiguous = try JSONEncoder().encode([first, duplicate])
        expectInvalid { _ = try ProfileKeychain.decode(ambiguous) }
        expectInvalid { _ = try ProfileKeychain.encode([first, duplicate]) }
        expectInvalid { _ = try ProfileKeychain.decode(Data("sample secret".utf8)) }
        let unrelated = NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "sample secret"])
        precondition(ProfileKeychain.message(for: unrelated) == nil)
    }

    private static func expectInvalid(_ operation: () throws -> Void) {
        do {
            try operation()
            preconditionFailure("Invalid server list accepted")
        } catch {
            precondition(ProfileKeychain.message(for: error) == "The server list is invalid.")
        }
    }
}
