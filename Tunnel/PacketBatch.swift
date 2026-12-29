import Darwin
import Foundation

// Go frames each IP packet with a two-byte, big-endian length. Validate the
// entire batch before offering any of it to Network Extension.
struct PacketBatch {
    static let mtu = 1500
    static let limit = 16
    private static let ipv4 = NSNumber(value: AF_INET)
    private static let ipv6 = NSNumber(value: AF_INET6)

    let packets: [Data]
    let families: [NSNumber]

    init?(_ batch: Data?) {
        guard let batch, !batch.isEmpty, batch.count <= Self.limit * (Self.mtu + 2) else { return nil }

        // Go reuses its buffer as soon as the callback returns. Copy once and
        // let all packet slices retain the same Swift-owned storage.
        let owned = batch.withUnsafeBytes { Data($0) }
        func length(at index: Int) -> Int {
            (Int(owned[index]) << 8) | Int(owned[index + 1])
        }

        var packets: [Data] = []
        var families: [NSNumber] = []
        packets.reserveCapacity(Self.limit)
        families.reserveCapacity(Self.limit)
        var index = owned.startIndex
        while index < owned.endIndex {
            guard owned.endIndex - index >= 2, packets.count < Self.limit else { return nil }
            let size = length(at: index)
            index += 2
            guard size >= 20, size <= Self.mtu, size <= owned.endIndex - index else { return nil }
            let first = owned[index]
            switch first >> 4 {
            case 4:
                let headerSize = Int(first & 0x0f) * 4
                guard headerSize >= 20, headerSize <= size, length(at: index + 2) == size else { return nil }
                families.append(Self.ipv4)
            case 6:
                guard size >= 40, length(at: index + 4) == size - 40 else { return nil }
                families.append(Self.ipv6)
            default:
                return nil
            }
            packets.append(owned[index..<(index + size)])
            index += size
        }
        self.packets = packets
        self.families = families
    }
}
