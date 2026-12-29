# Slate Tunnel

Slate Tunnel is a native **iOS app** that connects your iPhone to an existing Shadowsocks server. Built with SwiftUI, it supports static access keys, manual server setup, multiple saved profiles, and light and dark appearance. You supply the server. No subscription, account service, or server credentials are bundled.

**Development status** — The iPhone and simulator targets compile. The app has launched in Simulator, and the Go engine has passed encrypted TCP and UDP tests on localhost. **A signed VPN session on a physical iPhone is still unverified.** This repository contains source code and a screenshot gallery. There is no installable VPN release.

<p>
  <img src="Preview/servers.jpg" width="23%" alt="Server list and Connect button">
  <img src="Preview/import.jpg" width="23%" alt="Import a static access key">
  <img src="Preview/manual.jpg" width="23%" alt="Enter a server manually">
  <img src="Preview/dark-connected.jpg" width="23%" alt="Simulated connected state in dark appearance">
</p>

[All 14 screenshots](Preview/) show fictional servers and simulated connection states. Open [Preview/index.html](Preview/index.html) locally to browse and zoom. No server, Docker, or developer membership is needed to view the gallery.

For an optional localhost preview, run `docker compose up -d preview`, visit [127.0.0.1:8717](http://127.0.0.1:8717), and run `docker compose down` when finished. The container only serves the screenshot gallery.

## Choose a starting point

| Goal | What you need |
| --- | --- |
| See the screens | Download the source and open the local gallery. |
| Test the interface | A Mac, full Xcode with an iOS simulator, and Go 1.26.12 or later. The simulator can edit profiles. Connect is disabled. |
| Test the VPN | An iPhone on iOS 17 or later, Developer Mode, a compatible server, and a development team able to sign both targets with Network Extensions. |
| Publish on the App Store | Review the [VPN rules in guideline 5.4](https://developer.apple.com/app-store/review/guidelines/#vpn-apps), including organization enrollment, disclosures, and applicable territorial requirements. |

A free Personal Team cannot provision this app’s packet tunnel. An unsigned build checks compilation only. See [Apple’s iOS capability matrix](https://developer.apple.com/help/account/reference/supported-capabilities-ios/) and [packet tunnel requirements](https://developer.apple.com/documentation/networkextension/nepackettunnelprovider).

## Build from source

Open Xcode once to install its components. Select the full Xcode toolchain under **Settings → Locations → Command Line Tools**. Install [Go](https://go.dev/dl/) and make sure Python 3 is available for the gallery and check scripts. Run the commands from the project root.

```sh
./scripts/build-engine
open SlateTunnel.xcodeproj
```

The script downloads pinned dependencies, builds Go Mobile, and creates `EngineArtifacts/SlateCore.xcframework` for the device and simulator. Rerun it after editing the Go engine or changing its dependencies. The generated framework is ignored by Git.

Select the **SlateTunnel** scheme and an iPhone simulator, then press **Run**. Use fictitious credentials for interface testing.

### Run on a physical iPhone

1. Create `Signing.local.xcconfig` beside [Signing.xcconfig](Signing.xcconfig). The local file is ignored by Git. Use your own unique identifier and the team ID authorized for development.

   ```xcconfig
   SLATE_BUNDLE_IDENTIFIER = com.example.your-unique-slate-app
   DEVELOPMENT_TEAM = YOURTEAMID
   ```

2. In **Signing & Capabilities**, verify that **SlateTunnel** and **PacketTunnel** use the same team, automatic signing, and the existing Packet Tunnel Provider and Keychain Sharing entitlements. The extension identifier and shared Keychain group derive from the main identifier.
3. Pair the phone with Xcode and [enable Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device). Choose that phone as the run destination and press **Run**.
4. Tap **Add server**, paste a static `ss://` link or enter the server details, and save. Select the server, tap **Connect**, and review the iOS request to add a VPN configuration.
5. Verify that traffic actually reaches your server. A successful TCP probe and an iOS **Connected** status alone cannot confirm a correct Shadowsocks password.

## Server requirements

| Supported | Details |
| --- | --- |
| Access keys | Static SIP002 links, legacy Base64 links, compatible static Outline keys, or manual entry |
| Ciphers | ChaCha20-IETF-Poly1305, AES-128-GCM, AES-192-GCM, AES-256-GCM |
| Addresses | Hostnames, IPv4 and IPv6. Bracket IPv6 literals in access links. |
| Transport | TCP and UDP relay. The server needs IPv6 egress for IPv6 destinations. DNS uses UDP, with TCP available for fallback. |

Dynamic `ssconf://` keys, plugins, custom transport options, and Shadowsocks 2022 are unsupported. The relay currently limits each UDP payload to 16,317 bytes.

New access keys and passwords are limited to 16 KiB each. Percent-encode `@` and `/` inside a plaintext link password. Encoded credentials and legacy Base64 links remain supported. Long, multiline or direction-altering labels fall back to the hostname.

## Traffic and privacy

See the [security review](Docs/Security.md) for fixed issues, regression coverage and remaining device checks.

- The app and extension share a device-only Keychain item available after first unlock. App preferences store the selected profile ID. The iOS VPN configuration contains the hostname, profile ID and a revision ID. After upgrading or editing a server, connect once in Slate Tunnel to refresh VPN settings. The extension rejects outdated selections before forwarding packets.
- The dashboard and server editor cover their contents when inactive to limit disclosure in the app switcher. The app reads pasted keys only on user action. Pasting a key does not remove it from the clipboard.
- The extension resolves and probes the server before installing tunnel routes. This initial hostname lookup can use the current network’s DNS. It opens a TCP connection to the server without testing the password.
- The extension requests IPv4 and IPv6 default routes and Cloudflare DNS at `1.1.1.1` and `1.0.0.1`. The VPN configuration enables `includeAllNetworks` to restrict Internet traffic during transitions and **asks iOS to keep local network traffic outside the tunnel**. [iOS also exempts certain system traffic](https://developer.apple.com/documentation/networkextension/routing-your-vpn-network-traffic). There is no always-on kill switch. Once disconnected, traffic can use the regular network.
- The server operator can observe destinations and any application traffic that lacks its own encryption. Use a server you trust and keep using HTTPS. The app has no analytics or advertising SDK.
- Never post real access keys, passwords, provisioning profiles, device identifiers, or unredacted logs in issues or commits. The included screenshots and tests use sample data.

## How the tunnel works

The [SwiftUI app](App/) saves profiles and manages the iOS VPN configuration. The [packet tunnel extension](Tunnel/PacketTunnelProvider.swift) reads the selected profile and sends IP packets across a Swift and Objective-C bridge. The [Go engine](Engine/core/engine.go) uses gVisor and tun2socks to handle TCP and UDP, then the Outline SDK to reach the configured Shadowsocks server. Returned packets go back to iOS through the packet flow.

The extension uses bounded flow pools, reserves capacity for DNS, batches packets without waiting for a batch to fill, and uses idle deadlines for UDP. These choices target CPU and memory overhead. [Performance notes](Docs/Performance.md) include host benchmarks and a device measurement plan. Battery savings have not been measured on an iPhone.

## Verify a checkout

```sh
./scripts/check
./scripts/check --build
```

The first command validates project metadata, tests the Swift profile, Keychain record format, VPN settings, status and packet handling, packs the 14-screen gallery, verifies modules, and runs Go vet and the race detector. The second runs those checks again, rebuilds the engine, and verifies unsigned Release bundles for iPhone and simulator. Both commands use two Go workers by default. No Apple signing credentials are required.

The encrypted tests start temporary echo peers on `127.0.0.1` and close them at completion. They do not connect to a production proxy or change the Mac’s routing. The tests exercise IPv4 and IPv6, DNS under load, fragmented datagrams, TCP half-close, malformed input, cancellation, and output failure.

For screenshots, boot one simulator and run `./scripts/capture-preview`. The script installs an isolated fixture with simulated states, writes images to `.build/screenshots/`, then uninstalls the fixture. Shut down the simulator afterward. Run `./scripts/pack-preview` to produce a single offline HTML gallery under `.build/`.

### Dependency advisories

Run the optional [Go advisory check](https://go.dev/doc/security/vuln/) for the iOS engine, Mac tests and mobile build tools. It contacts Go’s public database by default.

```sh
mkdir -p .build/security-tools
GOBIN="$PWD/.build/security-tools" go install golang.org/x/vuln/cmd/govulncheck@v1.11.0
PATH="$PWD/.build/security-tools:$PATH" ./scripts/check-advisories
```

For an offline scan, install the toolchain and scanner and cache the module dependencies first. Set `GOPROXY=off` and set `SLATE_VULN_DB` to a file URL for an unpacked [database snapshot](https://go.dev/doc/security/vuln/database).

The scanner checks known Go advisories. Swift, iOS routing behavior, signing and the security of a chosen server require separate review. Keep raw Xcode logs and diagnostic captures private.

### Physical-device checklist

- Compare the public IP before and after connecting with a server you control. Verify DNS, IPv4, IPv6, UDP, and ordinary HTTPS requests. Confirm the original route returns after disconnection.
- Try an incorrect password, an unreachable host, and a server without UDP relay. Verify the failure symptoms and recovery. No authentication handshake is available at startup.
- Cancel during startup and immediately reconnect. Switch between Wi-Fi and cellular, then test after sleep and unlock. The server IP is resolved at startup, so a change of address can require reconnecting.
- Disconnect and edit the last server you used. A start from iOS Settings should fail until the next in-app connection refreshes the record. Test deletion, rapid restart, and a locked-screen connection after the first unlock.
- Confirm that neither the dashboard nor the editor reveals a server in the app switcher. Verify LAN routing separately from public Internet traffic and check for unintended Internet traffic during Wi-Fi to cellular transitions.
- Before distributing any binary, review the archive’s privacy report, compiled dependencies, applicable notices, export requirements, and Apple’s current distribution terms. The app manifest declares its use of local user defaults. A full distribution review is still outstanding.

## Licensing

Slate Tunnel’s original code is licensed under the [MIT License](LICENSE). Bundled fonts and third-party dependencies retain their [respective licenses](THIRD_PARTY_NOTICES.md).
