# Third-party notices

This repository includes two font families and their licenses. The build downloads Go modules at the versions in [go.mod](Engine/go.mod) and verifies them against [go.sum](Engine/go.sum). The generated framework and Apple SDKs are excluded from the source publication.

## Files distributed with the app

| Font | Copyright | License |
| --- | --- | --- |
| [Manrope](https://github.com/googlefonts/manrope) | 2018 The Manrope Project Authors | [SIL Open Font License 1.1](App/Fonts/Manrope-OFL.txt) |
| [Space Grotesk](https://github.com/floriankarsten/space-grotesk) | 2020 The Space Grotesk Project Authors | [SIL Open Font License 1.1](App/Fonts/SpaceGrotesk-OFL.txt) |

The app copies the entire Fonts folder into its bundle, including both license files.

## Dependencies used by the build

| Component | Purpose | Upstream terms |
| --- | --- | --- |
| [Outline SDK](https://github.com/OutlineFoundation/outline-sdk) | Encrypted transport | [Apache 2.0](Docs/Licenses/Apache-2.0.txt) |
| [go-shadowsocks2](https://github.com/shadowsocks/go-shadowsocks2) | SOCKS address handling and local test peer | [Apache 2.0](Docs/Licenses/Apache-2.0.txt) |
| [tun2socks](https://github.com/xjasonlyu/tun2socks) | TCP and UDP flow adapters | [MIT](Docs/Licenses/tun2socks.txt) |
| [gVisor](https://github.com/google/gvisor) | Userspace IP stack | [Apache 2.0 and file-specific notices](Docs/Licenses/gvisor.txt) |
| [btree](https://github.com/google/btree) and [go-bloom](https://github.com/riobard/go-bloom) | Transitive dependencies | [Apache 2.0](Docs/Licenses/Apache-2.0.txt) |
| [Go](https://go.dev/), [Go Mobile](https://pkg.go.dev/golang.org/x/mobile) and Go project subrepositories | Runtime, bindings and supporting libraries | [BSD 3-Clause](Docs/Licenses/Go.txt) and [additional patent grant](Docs/Licenses/Go-PATENTS.txt) |
| [gopacket](https://github.com/google/gopacket) | Test packet generation and decoding | [BSD 3-Clause](Docs/Licenses/gopacket.txt) |

License copies are from the pinned modules. These licenses apply to their respective components. Before shipping a binary, review the actual linked components and include all applicable copyright, license and attribution notices with that distribution.
