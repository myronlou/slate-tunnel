import Foundation
import NetworkExtension
import SwiftUI

@MainActor
final class VPNModel: ObservableObject {
    enum Status {
        case disconnected, connecting, connected, reconnecting, disconnecting, unknown

        var title: String {
            switch self {
            case .disconnected: "Disconnected"
            case .connecting: "Connecting"
            case .connected: "Connected"
            case .reconnecting: "Reconnecting"
            case .disconnecting: "Disconnecting"
            case .unknown: "Status unknown"
            }
        }

        var isTransition: Bool {
            self == .connecting || self == .reconnecting || self == .disconnecting
        }

        func displayedID(selected: UUID?, active: UUID?) -> UUID? {
            switch self {
            case .unknown: nil
            case .disconnected: selected
            default: active
            }
        }
    }

    @Published private(set) var profiles: [ServerProfile] = []
    @Published private(set) var selectedID: UUID?
    @Published private(set) var activeID: UUID?
    @Published private(set) var status = Status.disconnected
    @Published private(set) var working = false
    @Published private(set) var profilesAvailable = false
    @Published var issue: String?

    private let selectionKey = "selectedServer"
    private let providerID = (Bundle.main.bundleIdentifier ?? "io.slatetunnel.ios") + ".PacketTunnel"
    private var manager: NETunnelProviderManager?
    enum ControlRequest: Equatable {
        case start(sawConnecting: Bool)
        case stop(waitingForStart: Bool)

        enum Response { case wait, connecting, stopAgain, complete }

        // iOS can still report its previous status immediately after a request.
        // A notification from our connection is stronger evidence than a poll.
        func response(to status: Status, notified: Bool) -> Response {
            switch self {
            case .start(let sawConnecting):
                if status == .disconnected && !sawConnecting && !notified { return .wait }
                return status == .connecting ? .connecting : .complete
            case .stop(let waitingForStart):
                if status == .disconnected {
                    return waitingForStart && !notified ? .wait : .complete
                }
                return waitingForStart && status != .disconnecting ? .stopAgain : .wait
            }
        }
    }
    private var request: ControlRequest?
    private var requestTimeout: Task<Void, Never>?
    private var disconnectError: Task<Void, Never>?
    private var userStopped = false

    #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
    let screenshotEditor: ServerEditor.Route?
    let screenshotDeletion: ServerProfile?
    let screenshotDark: Bool

    init() {
        let scene = ProcessInfo.processInfo.environment["SLATE_SCREEN"] ?? "home"
        let toronto = try! ServerProfile(name: "Toronto", host: "toronto.example", port: "8388",
                                         cipher: .aes128, password: "sample")
        screenshotDark = scene.hasPrefix("dark-")
        screenshotDeletion = scene == "delete" ? toronto : nil
        switch scene {
        case "import", "manual", "invalid": screenshotEditor = .add
        case "edit", "dark-edit": screenshotEditor = .edit(toronto)
        default: screenshotEditor = nil
        }
        profilesAvailable = true
        guard !["home", "import", "manual", "invalid"].contains(scene) else { return }
        profiles = [
            toronto,
            try! ServerProfile(name: "London", host: "london.example", port: "443",
                               cipher: .chacha20, password: "sample"),
            try! ServerProfile(name: "Singapore", host: "singapore.example", port: "8443",
                               cipher: .aes256, password: "sample")
        ]
        selectedID = scene == "dark-connected" ? profiles[1].id : toronto.id
        switch scene {
        case "connecting": status = .connecting
        case "connected", "dark-connected": status = .connected
        case "reconnecting": status = .reconnecting
        case "disconnecting": status = .disconnecting
        case "error": issue = TunnelFailure.serverUnreachable.message
        default: break
        }
        if status != .disconnected { activeID = selectedID }
    }
    #endif

    var selectedProfile: ServerProfile? { profiles.first { $0.id == selectedID } }
    var displayedProfile: ServerProfile? {
        let id = status.displayedID(selected: selectedID, active: activeID)
        return profiles.first { $0.id == id }
    }

    var canEditProfiles: Bool { profilesAvailable && !working && status == .disconnected }
    var canStopUnverified: Bool {
        guard status == .unknown else { return false }
        let cached = state(of: manager?.connection.status)
        return cached == .connected || cached == .connecting || cached == .reconnecting
    }

    var supportsVPN: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    func refresh() async {
        guard !working else { return }
        working = true
        defer { working = false }

        do {
            let storedProfiles = try ProfileKeychain.read()
            if profiles != storedProfiles { profiles = storedProfiles }
            if !profilesAvailable { profilesAvailable = true }
            let storedID = UserDefaults.standard.string(forKey: selectionKey).flatMap(UUID.init(uuidString:))
            selectExisting(storedID)
        } catch {
            if profilesAvailable { profilesAvailable = false }
            if !profiles.isEmpty { profiles = [] }
            selectedID = nil
            issue = ProfileKeychain.message(for: error) ?? "The saved servers could not be read."
        }

        guard supportsVPN else { return }
        do {
            if request == nil {
                manager = try await storedManager()
                // Only a successful reload can clear an unverified state.
                if status == .unknown { status = state(of: manager?.connection.status) }
            }
            updateConnectionStatus()
        } catch {
            if issue == nil { issue = connectionMessage(error) }
        }
    }

    func select(_ id: UUID) {
        guard canEditProfiles else { return }
        selectExisting(id)
    }

    func save(_ profile: ServerProfile) throws {
        guard canEditProfiles else { throw TunnelFailure.busy }
        // A Settings-initiated start can precede its main-queue notification.
        if state(of: manager?.connection.status) != .disconnected {
            updateConnectionStatus()
            throw TunnelFailure.busy
        }
        var updated = profiles
        if let index = updated.firstIndex(where: { $0.id == profile.id }) {
            updated[index] = profile
        } else {
            updated.append(profile)
        }
        try ProfileKeychain.save(updated)
        profiles = updated
        selectExisting(profile.id)
    }

    func delete(_ id: UUID) async {
        guard canEditProfiles else { return }
        working = true
        defer { working = false }
        do {
            if supportsVPN, let stored = try await storedManager(),
               TunnelConfiguration.profileID(in: stored.protocolConfiguration) == id {
                // Recheck because Settings can start the VPN while the app is open.
                guard state(of: stored.connection.status) == .disconnected else {
                    manager = stored
                    updateConnectionStatus()
                    throw TunnelFailure.busy
                }
                try await stored.removeFromPreferences()
                manager = nil
                updateConnectionStatus()
            }
            let updated = profiles.filter { $0.id != id }
            try ProfileKeychain.save(updated)
            profiles = updated
            selectExisting(selectedID)
        } catch {
            issue = connectionMessage(error)
        }
    }

    func connect() async {
        guard supportsVPN, canEditProfiles, let profile = selectedProfile else { return }
        working = true
        defer { working = false }
        disconnectError?.cancel()

        do {
            let vpn = try await storedManager() ?? NETunnelProviderManager()
            manager = vpn
            updateConnectionStatus()
            guard status == .disconnected else { return }

            if !configured(vpn, for: profile) {
                vpn.protocolConfiguration = TunnelConfiguration.make(for: profile, providerID: providerID)
                vpn.localizedDescription = "Slate Tunnel"
                vpn.isEnabled = true
                vpn.isOnDemandEnabled = false
                vpn.onDemandRules = nil
                try await vpn.saveToPreferences()
                do {
                    try await vpn.loadFromPreferences()
                } catch {
                    markStatusUnknown()
                    throw error
                }
                updateConnectionStatus()
                guard status == .disconnected else { return }
                guard configured(vpn, for: profile) else {
                    issue = "The VPN configuration changed. Select the server and try again."
                    return
                }
            }
            activeID = profile.id

            userStopped = false
            request = .start(sawConnecting: false)
            status = .connecting
            try vpn.connection.startVPNTunnel()
            updateConnectionStatus()
            if case .start = request {
                watchRequest(for: .seconds(20)) { model in
                    guard case .start = model.request else { return }
                    let systemStatus = model.state(of: model.manager?.connection.status)
                    if systemStatus == .connected || systemStatus == .reconnecting {
                        model.updateConnectionStatus()
                    } else {
                        model.issue = "The VPN took too long to start. Check the server and try again."
                        model.requestStop()
                    }
                }
            }
        } catch {
            finishRequest()
            if status != .unknown { status = state(of: manager?.connection.status) }
            issue = connectionMessage(error)
        }
    }

    func disconnect() {
        guard !working else { return }
        if canStopUnverified {
            manager?.connection.stopVPNTunnel()
            Task { await refresh() }
            return
        }
        guard status == .connected || status == .connecting || status == .reconnecting else { return }
        requestStop()
    }

    private func requestStop() {
        requestTimeout?.cancel()
        userStopped = true
        let pendingStart = request == .start(sawConnecting: false)
            && state(of: manager?.connection.status) == .disconnected
        request = .stop(waitingForStart: pendingStart)
        status = .disconnecting
        manager?.connection.stopVPNTunnel()
        updateConnectionStatus()
        if case .stop = request {
            watchRequest(for: .seconds(10)) { model in
                model.finishRequest()
                model.updateConnectionStatus()
                if model.status != .disconnecting { model.userStopped = false }
                if model.status != .disconnected && model.issue == nil {
                    model.issue = "iOS has not finished disconnecting. Check the VPN status in Settings."
                }
            }
        }
    }

    func updateConnectionStatus(changedConnection: NEVPNConnection? = nil) {
        guard status != .unknown else { return }
        let previous = status
        let connection = manager?.connection
        if let changedConnection, changedConnection !== connection { return }
        let updated = state(of: connection?.status)
        if let pending = request {
            switch pending.response(to: updated, notified: changedConnection != nil) {
            case .wait:
                return
            case .stopAgain:
                request = .stop(waitingForStart: false)
                connection?.stopVPNTunnel()
                return
            case .connecting:
                request = .start(sawConnecting: true)
            case .complete:
                finishRequest()
            }
        }
        // Do not display the edited server as the peer of a previous session.
        let updatedID = manager.flatMap { vpn -> UUID? in
            guard let id = TunnelConfiguration.profileID(in: vpn.protocolConfiguration),
                  let profile = profiles.first(where: { $0.id == id }),
                  configured(vpn, for: profile) else { return nil }
            return id
        }
        if activeID != updatedID { activeID = updatedID }
        if status != updated { status = updated }

        if updated != .disconnected { disconnectError?.cancel() }
        if updated == .disconnected && previous != .disconnected && previous != .unknown {
            let intentional = userStopped
            userStopped = false
            if !intentional, let connection {
                disconnectError?.cancel()
                disconnectError = Task { [weak self] in
                    do {
                        try await connection.fetchLastDisconnectError()
                    } catch {
                        guard !Task.isCancelled, let self, self.status == .disconnected,
                              self.manager?.connection === connection else { return }
                        self.issue = self.connectionMessage(error)
                    }
                }
            }
        }
    }

    private func watchRequest(for duration: Duration, action: @escaping (VPNModel) -> Void) {
        requestTimeout = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }

    private func finishRequest() {
        request = nil
        requestTimeout?.cancel()
        requestTimeout = nil
    }

    private func selectExisting(_ id: UUID?) {
        let resolvedID = profiles.first(where: { $0.id == id })?.id ?? profiles.first?.id
        if selectedID != resolvedID { selectedID = resolvedID }
        let storedValue = resolvedID?.uuidString
        let defaults = UserDefaults.standard
        if defaults.string(forKey: selectionKey) != storedValue {
            defaults.set(storedValue, forKey: selectionKey)
        }
    }

    private func storedManager() async throws -> NETunnelProviderManager? {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            let owned = managers.filter {
                ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
            }
            // A restored or duplicated configuration must not hide an active
            // connection behind the first disconnected entry.
            return owned.first { state(of: $0.connection.status) != .disconnected } ?? owned.first
        } catch {
            markStatusUnknown()
            throw error
        }
    }

    func markStatusUnknown() {
        // Keep the cached connection available for a stop request only.
        activeID = nil
        status = .unknown
        disconnectError?.cancel()
    }

    private func configured(_ manager: NETunnelProviderManager, for profile: ServerProfile) -> Bool {
        manager.isEnabled && !manager.isOnDemandEnabled && (manager.onDemandRules?.isEmpty ?? true)
            && TunnelConfiguration.matches(manager.protocolConfiguration, profile: profile, providerID: providerID)
    }

    private func state(of value: NEVPNStatus?) -> Status {
        switch value {
        case .connecting: .connecting
        case .connected: .connected
        case .reasserting: .reconnecting
        case .disconnecting: .disconnecting
        case .disconnected, .invalid, nil: .disconnected
        @unknown default: .unknown
        }
    }

    func connectionMessage(_ error: Error) -> String {
        if let message = ProfileKeychain.message(for: error) { return message }
        let failure = error as NSError
        if failure.domain == TunnelFailure.errorDomain, let reason = TunnelFailure(rawValue: failure.code) {
            return reason.message
        }
        if failure.domain == NEVPNErrorDomain, failure.code == NEVPNError.configurationReadWriteFailed.rawValue {
            return "iOS could not save or read the VPN. Allow VPN configuration when prompted and check Network Extension signing in Xcode."
        }
        // Errors returned by other processes can include configuration details.
        return "iOS could not complete the VPN request. Check VPN status in Settings and try again."
    }
}
