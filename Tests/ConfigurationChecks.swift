import Foundation
import NetworkExtension

// Build and modify protocol objects in memory. No VPN preferences are loaded or saved.
enum ConfigurationChecks {
    @MainActor static func run() throws {
        let provider = "example.slate.PacketTunnel"
        let profile = try ServerProfile(name: "Test", host: "edge.example", port: "443",
                                        cipher: .aes256, password: "synthetic-secret")
        let configuration = TunnelConfiguration.make(for: profile, providerID: provider)
        precondition(TunnelConfiguration.matches(configuration, profile: profile, providerID: provider))
        precondition(configuration.serverAddress == profile.host)
        precondition(configuration.username == nil && configuration.passwordReference == nil)
        precondition(configuration.identityReference == nil && configuration.identityDataPassword == nil)
        precondition(configuration.providerConfiguration as? [String: String] == [
            "profileID": profile.id.uuidString, "revision": profile.revision.uuidString
        ])

        let stored = try JSONEncoder().encode(profile)
        let restored = try JSONDecoder().decode(ServerProfile.self, from: stored)
        precondition(TunnelConfiguration.matches(configuration, profile: restored, providerID: provider))

        // The app and extension decode old records independently.
        var legacy = try JSONSerialization.jsonObject(with: stored) as! [String: Any]
        legacy.removeValue(forKey: "revision")
        let original = try JSONSerialization.data(withJSONObject: legacy)
        let app = try JSONDecoder().decode(ServerProfile.self, from: original)
        let tunnel = try JSONDecoder().decode(ServerProfile.self, from: original)
        precondition(app.revision == profile.id && tunnel == app)
        let migrated = TunnelConfiguration.make(for: app, providerID: provider)
        precondition(TunnelConfiguration.matches(migrated, profile: tunnel, providerID: provider))

        // Edits preserve the server ID. The original Settings entry must still be rejected.
        for (name, password) in [("Renamed", profile.password), (profile.name, "replacement")] {
            let edited = try ServerProfile(id: profile.id, name: name, host: profile.host,
                                           port: "443", cipher: profile.cipher, password: password)
            precondition(edited.revision != profile.revision)
            precondition(!TunnelConfiguration.matches(configuration, profile: edited, providerID: provider))
        }

        func reject(_ modify: (NETunnelProviderProtocol) -> Void) {
            let candidate = TunnelConfiguration.make(for: profile, providerID: provider)
            modify(candidate)
            precondition(!TunnelConfiguration.matches(candidate, profile: profile, providerID: provider))
        }
        reject { $0.providerBundleIdentifier = "example.other" }
        reject { $0.serverAddress = "other.example" }
        reject { $0.includeAllNetworks = false }
        reject { $0.excludeLocalNetworks = false }
        reject { $0.proxySettings = NEProxySettings() }
        reject { $0.username = "unexpected" }
        reject { $0.passwordReference = Data([1]) }
        reject { $0.identityData = Data([1]) }
        reject { $0.providerConfiguration = nil }
        reject { $0.providerConfiguration = ["profileID": profile.id.uuidString] }
        reject { $0.providerConfiguration?["profileID"] = UUID().uuidString }
        reject { $0.providerConfiguration?["revision"] = UUID().uuidString }
        reject { $0.providerConfiguration?["extra"] = "unexpected" }

        let model = VPNModel()
        model.markStatusUnknown()
        model.updateConnectionStatus() // A stale notification must not clear the warning.
        precondition(model.status == .unknown && !model.canEditProfiles)
        precondition(model.displayedProfile == nil && !model.canStopUnverified)
        precondition(model.status.displayedID(selected: profile.id, active: profile.id) == nil)

        let details = [NSLocalizedDescriptionKey: profile.password]
        let unexpected = NSError(domain: "example", code: 42, userInfo: details)
        precondition(!model.connectionMessage(unexpected).contains(profile.password))
        let stale = NSError(domain: TunnelFailure.errorDomain, code: TunnelFailure.staleConfiguration.rawValue,
                            userInfo: details)
        precondition(model.connectionMessage(stale) == TunnelFailure.staleConfiguration.message)
    }
}
