import Darwin
import Foundation

enum PacketBatchChecks {
    static func run() {
        let v4 = frame(first: 0x45, size: 20)
        let v6 = frame(first: 0x60, size: 48)
        var bytes = v4 + v6
        bytes.withUnsafeMutableBytes { buffer in
            let borrowed = Data(bytesNoCopy: buffer.baseAddress!, count: buffer.count, deallocator: .none)
            guard let decoded = PacketBatch(borrowed) else {
                preconditionFailure("Mixed IPv4 and IPv6 input was rejected")
            }
            // The Go callback is free to reuse this storage immediately.
            buffer[2] = 0
            precondition(decoded.packets == [v4.dropFirst(2), v6.dropFirst(2)])
            precondition(decoded.families == [NSNumber(value: AF_INET), NSNumber(value: AF_INET6)])
        }

        let full = frame(first: 0x46, size: PacketBatch.mtu)
        var atLimit = Data()
        for _ in 0..<PacketBatch.limit { atLimit.append(full) }
        precondition(PacketBatch(atLimit)?.packets.count == PacketBatch.limit)
        precondition(PacketBatch(atLimit + v4) == nil)
        var tooMany = Data()
        for _ in 0...PacketBatch.limit { tooMany.append(v4) }
        precondition(PacketBatch(tooMany) == nil)

        precondition(PacketBatch(nil) == nil && PacketBatch(Data()) == nil)
        var wrongV4Length = v4
        wrongV4Length[5] = 21
        var wrongV6Length = v6
        wrongV6Length[7] = 0
        for invalid in [Data([0]), Data([0, 0]), v4.dropLast(), frame(first: 0x70, size: 40),
                        frame(first: 0x45, size: 19), frame(first: 0x44, size: 20),
                        frame(first: 0x46, size: 20), frame(first: 0x60, size: 39),
                        frame(first: 0x45, size: PacketBatch.mtu + 1), wrongV4Length, wrongV6Length] {
            precondition(PacketBatch(v4 + invalid) == nil, "Invalid tail allowed partial delivery")
        }
    }

    private static func frame(first: UInt8, size: Int) -> Data {
        var data = Data(repeating: 0, count: size + 2)
        data[0] = UInt8(size >> 8)
        data[1] = UInt8(truncatingIfNeeded: size)
        data[2] = first
        let ipv6 = first >> 4 == 6
        let length = ipv6 ? max(size - 40, 0) : size
        let offset = ipv6 ? 6 : 4
        data[offset] = UInt8(length >> 8)
        data[offset + 1] = UInt8(truncatingIfNeeded: length)
        return data
    }
}
