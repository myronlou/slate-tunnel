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
    private var readPending = false

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        control.async { [self] in
            guard self.session == nil else {
                completionHandler(TunnelFailure.busy)
                return
            }
            guard let configuration = self.protocolConfiguration as? NETunnelProviderProtocol,
                  let storedID = configuration.providerConfiguration?[ProfileKeychain.profileIDKey] as? String,
                  let id = UUID(uuidString: storedID) else {
                completionHandler(TunnelFailure.missingProfile)
                return
            }
            let profiles: [ServerProfile]
            do {
                profiles = try ProfileKeychain.read()
            } catch {
                completionHandler(TunnelFailure.keychainUnavailable)
                return
            }
            guard let profile = profiles.first(where: { $0.id == id }) else {
                completionHandler(TunnelFailure.missingProfile)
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
            self.requestPackets()
        }
    }

    private func requestPackets() {
        guard !readPending, let engine = readerEngine else { return }
        readPending = true
        packetFlow.readPackets { [weak self, weak engine] packets, _ in
            guard let self else { return }
            self.input.async { [weak engine] in
                self.readPending = false
                // A read may complete after a stop or a new tunnel starts.
                if let engine, self.readerEngine === engine {
                    self.packetInput.send(packets, to: engine)
                }
                self.requestPackets()
            }
        }
    }

    private func end(_ session: Session, because failure: TunnelFailure) {
        self.session = nil
        input.async {
            self.readerEngine = nil
            self.packetInput.reset()
        }
        session.probe?.cancel()
        session.sink?.invalidate()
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
    static let mtu = 1500
    static let batchLimit = 16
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
    private static let ipv4 = NSNumber(value: AF_INET)
    private static let ipv6 = NSNumber(value: AF_INET6)
    private let flow: NEPacketTunnelFlow
    private let lock = NSLock()
    private var active = true

    init(flow: NEPacketTunnelFlow) {
        self.flow = flow
    }

    func writePackets(_ batch: Data?) -> Bool {
        guard let batch, !batch.isEmpty,
              batch.count <= PacketInput.batchLimit * (PacketInput.mtu + 2) else { return false }
        // Go reuses the source buffer after this callback. The packet slices
        // must retain Swift-owned storage if Network Extension retains them.
        let owned = batch.withUnsafeBytes { bytes in
            Data(bytes: bytes.baseAddress!, count: bytes.count)
        }
        var packets: [Data] = []
        var families: [NSNumber] = []
        packets.reserveCapacity(PacketInput.batchLimit)
        families.reserveCapacity(PacketInput.batchLimit)
        var index = owned.startIndex
        while index < owned.endIndex {
            guard owned.endIndex - index >= 2, packets.count < PacketInput.batchLimit else { return false }
            let size = (Int(owned[index]) << 8) | Int(owned[index + 1])
            index += 2
            guard size > 0, size <= PacketInput.mtu, size <= owned.endIndex - index else { return false }
            let next = index + size
            switch owned[index] >> 4 {
            case 4:
                packets.append(owned[index..<next])
                families.append(Self.ipv4)
            case 6:
                packets.append(owned[index..<next])
                families.append(Self.ipv6)
            default:
                break
            }
            index = next
        }
        guard !packets.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return active && flow.writePackets(packets, withProtocols: families)
    }

    func invalidate() {
        lock.lock()
        active = false
        lock.unlock()
    }
}
