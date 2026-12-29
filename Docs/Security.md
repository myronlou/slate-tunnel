# Slate Tunnel security review

Review date 2026-12-28. This review covers the iOS app, packet tunnel, Go engine and local build tools. It did not evaluate a production Shadowsocks server or an Apple-signed VPN session.

## Findings and regression coverage

| Area | Change | Verification |
| --- | --- | --- |
| Saved VPN settings | A server edit could leave Settings pointing at the old host under the same profile ID. Both processes now check the provider, host, profile ID, revision and routing policy. The provider checks again before starting packet flow. | [Configuration tests](../Tests/ConfigurationChecks.swift) exercise stale and missing identifiers, edited profiles, extra settings and older records. |
| Status and privacy | Failed preference reads now show an unknown status with a retry action. The dashboard and editor cover server details when inactive. Unexpected errors use generic messages. | Stale notifications and error redaction have host tests. App-switcher appearance still needs visual verification. |
| Keychain and imports | Reject duplicate profile IDs, ambiguous link delimiters and oversized new secrets. Apply device-only protection on both insert and update. | [Keychain record tests](../Tests/KeychainChecks.swift) and [import tests](../Tests/ProfileSmoke.swift) use synthetic data. A disposable iOS 27.2 simulator also exercised Keychain insert, read, update and clearing, and a VPN protocol archive round trip. |
| Packet handling | Reject inconsistent IPv4 and IPv6 packet lengths before writing a batch. Ignore read callbacks from previous sessions. | [Framing tests](../Tests/PacketBatchChecks.swift) cover both families, malformed tails, buffer ownership and batch limits. Restart behavior still needs testing on an iPhone. |
| Teardown | Blocked writes could hold UDP slots open. Both directions now stop together. Engine shutdown waits for admitted workers and rejects new ones. | The [blocked-write regression](../Engine/core/datagrams_test.go) and [worker shutdown regression](../Engine/core/lifecycle_test.go) passed 20 repeated runs with the race detector. |

## Build and advisory results

Unsigned Release builds passed for iPhone and Simulator. The host Go race suite covered 92.2% of engine statements. Encrypted tests used temporary loopback peers. None of these checks establish that traffic on a real phone follows the intended routes.

Updated Go from 1.26.3 to 1.26.12 and `golang.org/x/crypto` from v0.53.0 to v0.59.0. Initial advisories affected dependencies without a reported call from the engine. After the updates, [govulncheck](https://go.dev/doc/security/vuln/) v1.11.0 reported no known vulnerabilities for the iOS arm64 engine, host tests or mobile build tools with the December 16, 2026 database snapshot. Future reports can change as new advisories are published.

Before release, follow the [physical-device checklist](../README.md#physical-device-checklist). In particular, verify shared Keychain access from the signed extension, VPN behavior across network changes, DNS routing, local network exclusions and recovery after a failed connection. A successful TCP probe does not authenticate a Shadowsocks server.
