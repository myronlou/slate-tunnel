import Foundation
import NetworkExtension

// The app and provider must agree on the selected record and its routing
// policy. The two opaque IDs are the only custom data written to VPN settings.
enum TunnelConfiguration {
    private static let revisionKey = "revision"

    static func make(for profile: ServerProfile, providerID: String) -> NETunnelProviderProtocol {
        let configuration = NETunnelProviderProtocol()
        configuration.providerBundleIdentifier = providerID
        configuration.serverAddress = profile.host
        configuration.providerConfiguration = [
            ProfileKeychain.profileIDKey: profile.id.uuidString,
            revisionKey: profile.revision.uuidString
        ]
        // Ask iOS to keep Internet traffic in the tunnel through network
        // transitions. Keep local device traffic off the remote server.
        configuration.includeAllNetworks = true
        configuration.excludeLocalNetworks = true
        return configuration
    }

    static func profileID(in configuration: NEVPNProtocol?) -> UUID? {
        let settings = (configuration as? NETunnelProviderProtocol)?.providerConfiguration
        return (settings?[ProfileKeychain.profileIDKey] as? String).flatMap(UUID.init(uuidString:))
    }

    static func matches(_ configuration: NEVPNProtocol?, profile: ServerProfile, providerID: String) -> Bool {
        guard let configuration = configuration as? NETunnelProviderProtocol,
              configuration.providerBundleIdentifier == providerID,
              configuration.serverAddress == profile.host,
              configuration.includeAllNetworks, configuration.excludeLocalNetworks,
              configuration.proxySettings == nil,
              configuration.username == nil, configuration.passwordReference == nil,
              configuration.identityReference == nil, configuration.identityData == nil,
              configuration.identityDataPassword == nil,
              let settings = configuration.providerConfiguration, settings.count == 2,
              profileID(in: configuration) == profile.id,
              settings[revisionKey] as? String == profile.revision.uuidString else { return false }
        return true
    }
}
