# Measuring Slate Tunnel

[Back to the project](../README.md)

These are local Mac measurements. Battery use, sustained throughput, and memory pressure on a physical iPhone still need to be measured.

## Energy design

- Packet reads of four or more packets use a reusable mutable buffer in groups of up to 16. The typed Objective-C bridge lets Go borrow these bytes for the synchronous call. The extension rearms reads on the input queue and forwards packets as soon as they arrive. [Apple packet flow API](https://developer.apple.com/documentation/networkextension/nepackettunnelflow/readpackets%28completionhandler%3A%29)
- The UDP relay encodes its destination once and reuses its I/O buffers. A read deadline controls idle expiry. A separate write deadline starts on the first valid reply and refreshes at most twice per idle interval to bound stalled delivery to the local stack. [Outline packet cipher API](https://github.com/OutlineFoundation/outline-sdk/blob/v0.1.0/transport/shadowsocks/packet.go)
- TCP sockets to the proxy start keepalive probes after 60 seconds of inactivity. iOS limits the Go runtime to at most four workers before the userspace stack is created and uses a 24 MiB soft Go memory limit. [Go keepalive options](https://pkg.go.dev/net#KeepAliveConfig) · [Go GC memory limit](https://go.dev/doc/gc-guide)
- Both Debug and Release compile the packet extension with Swift optimization enabled. The SwiftUI interface observes VPN events and publishes state when it changes.

## Historical host measurements

The initial tuning measurements used an Apple M3 Mac with Go 1.26.3. In the Swift bridge benchmark, the mutable buffer and typed bridge reduced framing and ingress-call time by 19–43% compared with the previous optimized immutable-buffer approach. Tests of valid packets covered batching, short reads, buffer resizing, and buffer reset.

The encrypted UDP benchmark includes the userspace IP stack, client and local encrypted echo server, and operating-system socket calls. The table shows the median of three matched runs, with one datagram outstanding at a time. CPU time covers the entire benchmark process.

| Cipher and payload | Allocations before → after | CPU time before → after |
| --- | ---: | ---: |
| AES-128-GCM, 64 B | 92 → 83 | 36.84 → 36.97 µs |
| AES-128-GCM, 1200 B | 92 → 83 | 38.08 → 37.94 µs |
| ChaCha20-IETF-Poly1305, 64 B | 100 → 91 | 35.83 → 34.94 µs |
| ChaCha20-IETF-Poly1305, 1200 B | 100 → 91 | 41.00 → 39.99 µs |

The optimized UDP profile attributed roughly half of sampled CPU time to system calls and 91% of allocated bytes to the SDK's per-packet AEAD construction across the two peers. Classic Shadowsocks AEAD derives a fresh subkey from each UDP packet's salt. [Shadowsocks AEAD specification](https://shadowsocks.org/doc/aead.html)

The eight-stream TCP relay benchmark produced the following medians under a simulated 24 MiB Go memory budget on the same Mac. Each operation echoes a 16 KiB payload through an encrypted connection.

| Go workers | CPU per operation | Local throughput |
| ---: | ---: | ---: |
| 1 | 25.34 µs | 1292 MB/s |
| 2 | 27.81 µs | 2344 MB/s |
| 4 | 34.26 µs | 3487 MB/s |
| 8 | 67.79 µs | 3002 MB/s |

Four workers are the starting iOS ceiling because this test showed an improvement in concurrent throughput and CPU cost while allowing parallel transfers. Smaller worker counts are candidates for physical-device measurements. The results include the fixture’s encryption and networking work. The current host checks use two workers by default to reduce load on the development Mac.

For repeatable regression measurements, run the host benchmarks with a consistent Go version and network configuration.

```sh
(cd Engine && go test -run '^$' -bench '^BenchmarkEncrypted' -benchmem -benchtime=1s -count=3)
```

## Physical-device measurements

Compare two signed builds on the same unplugged iPhone. Keep the server, cipher, network, and display conditions the same. Record ten minutes connected with the screen locked. Repeat with a fixed-size download and upload, a UDP or QUIC transfer, and a connection resumed after idle on both Wi-Fi and cellular. If you have one build, also record these workloads disconnected to establish a baseline. Use Power Profiler on iOS 26 or later to compare CPU time, network use, peak memory, and overall device power. For the locked-screen run, record on the iPhone with Xcode disconnected so the phone can sleep. [Apple power profiling guide](https://developer.apple.com/documentation/xcode/measuring-your-app-s-power-use-with-power-profiler)
