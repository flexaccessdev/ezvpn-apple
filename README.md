# ezvpn-apple

A universal native iOS + macOS SwiftUI app running the [`ezvpn`](https://github.com/flexaccessdev/ezvpn)
IP-over-QUIC tunnel. The packet-tunnel provider ships as an **app extension on
iOS** and a **system extension on macOS** (the packaging Apple requires for
Developer ID distribution outside the App Store). **Scope:** dual-stack **split
tunnel** and experimental full tunnel, optional tunnel DNS on iOS only, and
macOS distribution via Developer ID + notarization
(`scripts/create-archive-macos.sh`).

It links `libezvpn.xcframework` (the Rust core, built from the sibling `../ezvpn`
repo and delivered via a local Swift package) into a `NEPacketTunnelProvider`.
The Rust core connects through iroh and carries IP packets in QUIC datagrams,
post-quantum resistant: an ML-KEM-1024 key exchange end to end and mutual
ML-DSA-87 authentication ([what post-quantum covers](https://flexaccess.dev/post-quantum)).
The Apple Network Extension owns the `utun` interface, routing, and IP/MTU config.

## What this app does and does not do

- ✅ Multiple saved VPN profiles, WireGuard-app style: a tunnel list where each
  profile is its own `NETunnelProviderManager` (name shown in Settings > VPN).
  Add/edit/rename/delete profiles; connect one at a time (activating a second
  automatically tears down the first). All profiles share the one PacketTunnel
  extension. Non-secret settings live in `providerConfiguration`; the auth
  key is never stored in `providerConfiguration`. On iOS it is a device-only
  data-protection Keychain item shared with the extension through a keychain
  access group, and the VPN protocol stores only its persistent reference. On
  macOS the app passes the key in `startTunnel(options:)`; the root system
  extension persists it in the System keychain for OS-initiated restarts.
- ✅ **Mutual post-quantum authentication.** Each profile pins the fingerprint
  (`SHA384:…`) of the server's authentication key, and the server must prove
  that key on every connection before the client sends its ML-DSA-87 public
  key and proof, or any VPN traffic. The client then authenticates with an ML-DSA-87 keypair in the shared FlexAccess key
  format (`mldsa87-sec:` / `mldsa87-pub:`, the same one `flexaccess-keys` and
  flextunnel use), signing the connection's TLS session (an ML-KEM-1024 key
  exchange); the server accepts it only if the key's public key ID
  (`mldsa87-id:…`, the public key's SHA-384 and a checksum) is in its
  `authorized_clients_file`. Keys are generated in-app through the Rust FFI
  (`ezvpn_generate_client_key`) — never reimplemented in Swift — and live in one
  shared, named list (the *Auth Keys* screen, Keychain-backed) that profiles
  reference by id, so one device identity can serve several profiles. A profile
  keeps its own Keychain copy of the selected key's secret, which is what the
  tunnel reads; public key IDs are re-derived from the secret
  (`ezvpn_client_public_key_id`), never stored.
- ✅ IPv4/IPv6 split tunnel. The server gateway/interface routes are always
  routed automatically; extra IPv4 and IPv6 CIDRs are optional.
- ✅ Experimental full tunnel: `0.0.0.0/0` and `::/0` route everything, as in
  the desktop CLI, and are installed as their `/1` halves the same way, so the
  physical network stays the primary service and keeps its DNS. The device's
  own on-link subnets stay more specific, so the local network stays off the
  tunnel, and the underlay bypass below keeps the
  relay and server addresses known at connect out of it (not ones learned
  later in the session). On iOS, set tunnel DNS servers too, so name lookups go
  through the tunnel.
- ✅ Optional tunnel DNS on iOS, including match domains for conditional
  forwarding because iOS ignores installed DNS profiles while a VPN is active.
  The macOS build leaves the system's DNS configuration untouched.
- ✅ Connects to an `ezvpn` server over iroh (direct or relay), handshakes,
  and sends each IP packet in a QUIC datagram.
- ✅ Underlay-bypass routing, like the desktop client's bootstrap bypass: at
  connect, the core computes every relay IP plus the server's candidate
  underlay addresses, and any **global-scope** address a routed prefix would
  capture is excluded from the tunnel (`excludedRoutes`), so the transport never
  self-captures. Private/LAN server addresses are intentionally kept in the
  tunnel. Static (handshake-time) only — the server's mid-session address
  publications are not re-applied.
- ✅ Simple manual connect/disconnect. Tunnel teardown follows wireguard-apple:
  `stopTunnel` completes only after the Rust data plane has actually stopped.
- ✅ On macOS, a native menu-bar icon provides quick profile connect/disconnect,
  main-window, and quit actions. Closing the main window removes the Dock icon
  while leaving the menu-bar controls running; reopening restores both.
- ✅ Stays connected across network changes: when the physical network changes
  (Wi-Fi ↔ cellular, different Wi-Fi, network lost and back) the tunnel stays up
  and the core moves the QUIC session to the new network, or reconnects it in
  place if it was lost meanwhile.
- ✅ Stands by on a network that a configured split-tunnel route overlaps (e.g.
  routing `192.168.0.0/16` while on a `192.168.1.0/24` Wi-Fi; the full-tunnel
  `/0` and `/1` routes are exempt): capturing the on-link subnet would cut off
  the LAN, including the gateway carrying the tunnel's own underlay traffic.
  On such a network, whether the tunnel is turned on there or the device moves
  onto it while connected, the tunnel stands by: it withdraws its routes and
  DNS, so the LAN works normally, and shows *Standby* with the overlap as the
  reason. It routes again on its own once the device
  leaves that network (see
  [Network overlap standby](https://github.com/flexaccessdev/ezvpn/blob/main/docs/Apple-App.md#network-overlap-standby)).
- ✅ Saves power on iOS: while nothing uses the tunnel, or it stands by, its
  connection is closed, so nothing wakes the radio, and the next packet the
  device sends into the tunnel opens it again. The system keeps showing the
  tunnel as connected, but until then nothing from the server's side gets
  through, so an app that only waits for a message does not receive it (see
  [Power use on iOS](docs/architecture.md#power-use-on-ios)).
- ✅ Debug: while connected, the app shows the *applied* interface state —
  assigned addresses, tunnel routes, active bypass (excluded) routes, and on
  iOS, DNS settings — queried live from the tunnel process over the WireGuard-style
  runtime-configuration app message (single byte `0`). It can also show a live
  iroh connection-path snapshot (direct/relay paths) via app message byte `1`.
- ✅ macOS distribution for anyone, outside the App Store: the tunnel ships as a
  system extension and `scripts/create-archive-macos.sh` produces a Developer-ID-
  signed, notarized, stapled `.dmg`. The app activates the extension via
  `OSSystemExtensionRequest` at first launch (approved once in System Settings);
  activation requires the app to run from `/Applications`.
- ❌ No App Store or TestFlight submission. iOS still installs only via a
  development-signed build to a registered device. A Packet Tunnel Provider
  cannot run in the iOS Simulator.

## Documentation

- [docs/building.md](docs/building.md) — prerequisites, generating the project,
  local FFI dev, signing, running on macOS/iOS, and the unit tests.
- [docs/distribution-macos.md](docs/distribution-macos.md) — producing a
  Developer-ID-signed, notarized `.dmg` locally or in CI (including the GitHub
  Actions secrets the macOS release workflow needs).
- [docs/architecture.md](docs/architecture.md) — how the app, extension, and
  Rust core fit together; logs; and operational notes.

## Install and use

- **macOS:** download the signed, notarized `ezvpn.dmg` from the
  [latest release](https://github.com/flexaccessdev/ezvpn-apple/releases/latest),
  drag **ezvpn** to Applications, and approve its network extension once in
  System Settings.
- **iOS:** there is no App Store or TestFlight build; build and sign it under
  your own team ([below](#ios-builds)).

## Using the app

The user guide — install, auth keys, profiles, split DNS, the menu bar, and
troubleshooting — is on the website:
[flexaccess.dev/ezvpn/apple](https://flexaccess.dev/ezvpn/apple).

### Server node id, key fingerprint and connection states

Where the **Server node id** and the **Server key fingerprint** come from, and
what each connection status means, are in the user guide:
[Before you start](https://flexaccess.dev/ezvpn/apple#before-you-start) and
[Connection states](https://flexaccess.dev/ezvpn/apple#connection-states).
Keep the states table there in step with the app's status strings.

## Releases

### macOS DMG

The DMG is produced by the **Release macOS DMG (Manual)** workflow
(`.github/workflows/release-macos.yml`): a real release on `main`, a prerelease
from any other branch. Each release carries its own version (`v<version>`,
shown in the app's footer next to the core version), and installing it
replaces the previous app and network extension. See
[docs/distribution-macos.md](docs/distribution-macos.md) for how the DMG is
built (locally or in CI).

### iOS builds

There is **no ready-to-run iOS download** and no prebuilt bundle to inspect. The
**Validate iOS (Manual)** workflow (`.github/workflows/validate-ios.yml`) only
runs the test suites (TunnelCore + app models) to validate the sources; it does
not build or attach an app bundle.

Running the iOS app means **building it from source under your own team.** A
Packet Tunnel Provider uses the restricted
`com.apple.developer.networking.networkextension` entitlement, which requires
**explicit, non-wildcard App IDs registered to your own paid team** — a shared
id can't be reused across accounts.

Follow [docs/building.md](docs/building.md): copy
`Developer.local.xcconfig.sample` to `Developer.local.xcconfig`, set your
`DEVELOPMENT_TEAM` **and** a `BUNDLE_ID_PREFIX` your team owns,
`xcodegen generate`, then build with `scripts/run-device-ios.sh <DEVICE_ID>`.
Xcode signs it as it builds. (Building the macOS app from source works the same
way with `scripts/run-macos.sh`.)

## License

MIT — see [LICENSE](LICENSE).
