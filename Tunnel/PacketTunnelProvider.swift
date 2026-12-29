import Darwin
import NetworkExtension
import SlateCore

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let control = DispatchQueue(label: "SlateTunnel.control")
    private let input = DispatchQueue(label: "SlateTunnel.input", qos: .userInitiated)
    private let output = DispatchQueue(label: "SlateTunnel.output", qos: .userInitiated)
    private let preflight = DispatchQueue(label: "SlateTunnel.preflight", qos: .userInitiated)
    private let packetInput = PacketInput()

    // Accessed only on the control queue.
    private var session: Session?

    // Accessed only on the input queue, including read rearming.
    private var readerEngine: CoreEngine?

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        control.async { [self] in
            guard self.session == nil else {
                completionHandler(TunnelFailure.busy)
                return
            }
            let profile: ServerProfile
            do {
                profile = try self.configuredProfile()
            } catch {
                completionHandler(error)
                return
            }

            guard let probe = CoreNewServerProbe(profile.endpoint) else {
                completionHandler(TunnelFailure.engineStart)
                return
            }
            let attempt = Session(probe: probe, completion: completionHandler)
            self.session = attempt
            self.preflight.async { [weak self] in
                let endpoint = probe.resolve()
                guard let self else { return }
                self.control.async {
                    self.prepare(attempt, profile: profile, endpoint: endpoint)
                }
            }
        }
    }

    private func configuredProfile() throws -> ServerProfile {
        let configuration = protocolConfiguration
        guard let id = TunnelConfiguration.profileID(in: configuration) else {
            throw TunnelFailure.missingProfile
        }
        guard let profiles = try? ProfileKeychain.read() else { throw TunnelFailure.keychainUnavailable }
        guard let profile = profiles.first(where: { $0.id == id }) else { throw TunnelFailure.missingProfile }
        guard let providerID = Bundle.main.bundleIdentifier,
              TunnelConfiguration.matches(configuration, profile: profile, providerID: providerID) else {
            throw TunnelFailure.staleConfiguration
        }
        return profile
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        control.async {
            if let session = self.session {
                self.end(session, because: .cancelled)
            }
            completionHandler()
        }
    }

    private func prepare(_ attempt: Session, profile: ServerProfile, endpoint: String) {
        guard session === attempt else { return }
        attempt.probe = nil
        guard let separator = endpoint.lastIndex(of: ":") else {
            end(attempt, because: .serverUnreachable)
            return
        }
        let peer = endpoint[..<separator].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard let engine = CoreNewEngine(endpoint, profile.cipher.rawValue, profile.password, nil) else {
            end(attempt, because: .engineStart)
            return
        }
        attempt.engine = engine
        setTunnelNetworkSettings(networkSettings(peer: peer)) { error in
            self.control.async {
                guard self.session === attempt else { return }
                guard error == nil else {
                    self.end(attempt, because: .networkSettings)
                    return
                }
                // Settings and the app can both change the selected record
                // while DNS, the probe or the system route request is pending.
                do {
                    let current = try self.configuredProfile()
                    guard current.id == profile.id, current.revision == profile.revision else {
                        throw TunnelFailure.staleConfiguration
                    }
                } catch {
                    self.end(attempt, because: error as? TunnelFailure ?? .staleConfiguration)
                    return
                }
                self.startPacketFlow(attempt, engine: engine)
                attempt.complete(nil)
            }
        }
    }

    private func startPacketFlow(_ attempt: Session, engine: CoreEngine) {
        let sink = PacketSink(flow: packetFlow)
        attempt.sink = sink
        output.async {
            engine.pump(sink)
            self.control.async {
                guard self.session === attempt else { return }
                self.end(attempt, because: .packetEngineStopped)
                self.cancelTunnelWithError(TunnelFailure.packetEngineStopped)
            }
        }
        input.async {
            self.readerEngine = engine
            self.requestPackets(for: engine)
        }
    }

    // Start one chain per engine. An outstanding read from a stopped session
    // must neither block the next engine nor rearm its own chain.
    private func requestPackets(for engine: CoreEngine) {
        packetFlow.readPackets { [weak self, weak engine] packets, _ in
            guard let self else { return }
            self.input.async { [weak engine] in
                guard let engine, self.readerEngine === engine else { return }
                self.packetInput.send(packets, to: engine)
                self.requestPackets(for: engine)
            }
        }
    }

    private func end(_ session: Session, because failure: TunnelFailure) {
        self.session = nil
        session.probe?.cancel()
        session.sink?.invalidate()
        // No task on the input queue waits on control. Drain it before
        // closing the engine and acknowledging stop to Network Extension.
        input.sync {
            self.readerEngine = nil
            self.packetInput.reset()
        }
        session.engine?.close()
        session.complete(failure)
    }

    private func networkSettings(peer: String) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: peer)
        settings.mtu = NSNumber(value: PacketInput.mtu)

        let ipv4 = NEIPv4Settings(addresses: ["198.18.0.1"], subnetMasks: ["255.255.255.0"])
        ipv4.includedRoutes = [.default()]
        settings.ipv4Settings = ipv4

        let ipv6 = NEIPv6Settings(addresses: ["fd66:8b52:2c32::1"], networkPrefixLengths: [64])
        ipv6.includedRoutes = [.default()]
        settings.ipv6Settings = ipv6

        let dns = NEDNSSettings(servers: ["1.1.1.1", "1.0.0.1"])
        dns.matchDomains = [""]
        settings.dnsSettings = dns
        return settings
    }
}

// Confined to the input queue so its storage can be reused across reads.
private final class PacketInput {
    static let mtu = PacketBatch.mtu
    static let batchLimit = PacketBatch.limit
    private static let batchMinimum = 4
    private var batch = NSMutableData()

    func send(_ packets: [Data], to engine: CoreEngine) {
        for offset in stride(from: 0, to: packets.count, by: Self.batchLimit) {
            let end = min(offset + Self.batchLimit, packets.count)
            let group = packets[offset..<end]
            // Small reads cost less to pass through directly than to pack.
            if group.count < Self.batchMinimum {
                autoreleasepool {
                    for packet in group {
                        engine.sendPacket(packet)
                    }
                }
                continue
            }

            var length = 0
            for packet in group where (1...Self.mtu).contains(packet.count) {
                length += 2 + packet.count
            }
            guard length > 0 else { continue }

            batch.length = length
            let target = batch.mutableBytes.assumingMemoryBound(to: UInt8.self)
            var index = 0
            for packet in group where (1...Self.mtu).contains(packet.count) {
                let size = packet.count
                target[index] = UInt8(size >> 8)
                target[index + 1] = UInt8(truncatingIfNeeded: size)
                packet.copyBytes(to: target.advanced(by: index + 2), count: size)
                index += 2 + size
            }
            autoreleasepool { SlateSendMutablePackets(engine, batch) }
        }
    }

    func reset() {
        batch = NSMutableData()
    }
}

private final class Session {
    var probe: CoreServerProbe?
    var engine: CoreEngine?
    var sink: PacketSink?
    private var completion: ((Error?) -> Void)?

    init(probe: CoreServerProbe, completion: @escaping (Error?) -> Void) {
        self.probe = probe
        self.completion = completion
    }

    func complete(_ error: Error?) {
        let handler = completion
        completion = nil
        handler?(error)
    }
}

private final class PacketSink: NSObject, CorePacketSinkProtocol {
    private let flow: NEPacketTunnelFlow
    private let lock = NSLock()
    private var active = true

    init(flow: NEPacketTunnelFlow) {
        self.flow = flow
    }

    func writePackets(_ batch: Data?) -> Bool {
        guard let decoded = PacketBatch(batch) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return active && flow.writePackets(decoded.packets, withProtocols: decoded.families)
    }

    func invalidate() {
        lock.lock()
        active = false
        lock.unlock()
    }
}
