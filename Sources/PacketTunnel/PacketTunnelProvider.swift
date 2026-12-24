import NetworkExtension
import Network
import Darwin
import os.log
import TunnelCore

/// The Packet Tunnel Provider: the process the OS runs to carry VPN traffic.
///
/// It bridges Apple's `NEPacketTunnelProvider` to the Rust core (libezvpn.a):
/// configure the tunnel interface from the server's handshake, hand the `utun`
/// fd to Rust, and let Rust run the framed IP data loop over a reliable QUIC stream.
class PacketTunnelProvider: NEPacketTunnelProvider {
    private let log = OSLog(subsystem: "ezvpn.PacketTunnel", category: "tunnel")
    private var handle: OpaquePointer?

    /// The cancel of the `ezvpn_connect` in flight, which retries while the
    /// server is unreachable: `stopTunnel` and `cancel(with:)` end it. Made
    /// and freed around each connect on `workQueue`, so a stop never cancels
    /// a freed one. Accessed on `workQueue` only.
    private var connectCancel: OpaquePointer?

    /// Serializes backend teardown and runtime-config queries, mirroring
    /// WireGuardAdapter's private work queue: `stopTunnel` completes only
    /// after `ezvpn_stop` has actually returned, and never blocks the
    /// provider's calling queue while the Rust side shuts down.
    private let workQueue = DispatchQueue(label: "ezvpn.PacketTunnel.workQueue")

    #if os(macOS)
    /// Where the secrets of a profile saved by an `EZVPN_KEYCHAIN=mock` run
    /// (`ProviderConfigKey.mockKeychain`) are kept instead of the System
    /// keychain: in memory, for the life of this extension process, shared
    /// by every tunnel it serves.
    private static let mockKeychain = InMemoryKeychain()

    /// The keychain that holds this profile's daemon-side secret copies.
    private static func daemonKeychain(conf: [String: Any]) -> AuthKeyKeychainClient {
        conf[ProviderConfigKey.mockKeychain] as? Bool == true ? mockKeychain.client : .security
    }

    /// Delete the System-keychain copies of the profiles the app deleted since
    /// its last connect (it cannot: they are this daemon's). Only real
    /// profiles are listed, so this goes to the System keychain whatever this
    /// profile is.
    private static func forgetDeletedProfiles(options: [String: NSObject]?, log: OSLog) {
        guard let ids = options?[TunnelStartOption.forgetProfileIDs] as? [String] else { return }
        for case let profileID? in ids.map(UUID.init(uuidString:)) {
            for service in [AuthKeyKeychain.service, AuthKeyKeychain.relayService] {
                do {
                    try AuthKeyKeychain.deleteDaemonSecret(for: profileID, service: service)
                } catch {
                    os_log(
                        "could not delete a deleted profile's secret: %{public}@",
                        log: log, type: .error, error.localizedDescription)
                }
            }
        }
    }
    #endif

    /// The session's full network settings: what the interface carries while
    /// the tunnel routes. Accessed on `workQueue` only.
    private var activeSettings: NEPacketTunnelNetworkSettings?

    /// What was last applied to the interface: `activeSettings`, or their
    /// standby form. The app queries it over `handleAppMessage` — the same
    /// runtime-configuration mechanism the WireGuard app uses. Accessed on
    /// `workQueue` only.
    private var appliedSettings: NEPacketTunnelNetworkSettings?

    /// Why the tunnel is on standby (the overlap), or nil while it routes. On
    /// standby the interface keeps its addresses but no routes or DNS, so the
    /// local network works normally, and the session is kept (on iOS suspended,
    /// see `suspendSoon`); the routes come back once no route overlaps.
    /// Accessed on `workQueue` only.
    private var standbyReason: String?

    /// The library is reconnecting a lost session in place
    /// (`EZVPN_EVENT_RECONNECTING` until `EZVPN_EVENT_RECONNECTED`).
    /// Accessed on `workQueue` only.
    private var sessionReconnecting = false

    /// `reconnectAfresh` is replacing the session. Accessed on `workQueue`
    /// only.
    private var replacingSession = false

    /// Set when `stopTunnel` runs, or the tunnel is cancelled, possibly while
    /// `ezvpn_connect` is still in flight (there is no handle
    /// to stop yet). The connect path checks it once the
    /// handshake returns and tears down instead of proceeding. Accessed on
    /// `workQueue` only.
    private var stopRequested = false

    /// Watches the physical network while the tunnel runs. The tunnel stays up
    /// across a change — Wi-Fi ↔ cellular, different Wi-Fi, network lost — and
    /// the Rust core moves the session to the new network or reconnects it in
    /// place; a network whose subnet a split-tunnel route overlaps puts it on
    /// standby (see `handlePathUpdate`). Accessed on `workQueue` only.
    private var networkMonitor: NWPathMonitor?

    /// The inputs of the last `connectAndStart`, kept so a `RECONFIGURE`
    /// event (the server handed back different network settings on an
    /// in-place reconnect) can connect afresh and re-apply them without the
    /// app. Accessed on `workQueue` only.
    private var lastStart: StartParams?

    private struct StartParams {
        let configStr: String
        let routes: [String]
        let routes6: [String]
        let dnsServers: [String]
        let dnsMatchDomains: [String]
    }

    override func startTunnel(
        options: [String: NSObject]?,
        completionHandler: @escaping (Error?) -> Void
    ) {
        ezvpn_init_logging()

        guard
            let proto = protocolConfiguration as? NETunnelProviderProtocol,
            let conf = proto.providerConfiguration
        else {
            completionHandler(Self.error("missing providerConfiguration"))
            return
        }

        let serverNodeID = conf[ProviderConfigKey.serverNodeID] as? String ?? ""
        let serverFingerprint = conf[ProviderConfigKey.serverFingerprint] as? String ?? ""
        let authKey: String
        do {
            #if os(macOS)
            // The system extension is a root daemon: it cannot see the user's
            // data-protection keychain, so the app hands the auth key over in
            // the start options on every app-initiated connect, and the provider
            // persists it in the System keychain (the daemon keychain) so
            // system-initiated restarts can connect without the app. A mock
            // profile's copy stays in memory instead (`daemonKeychain`).
            guard
                let idString = conf[ProviderConfigKey.profileID] as? String,
                let profileID = UUID(uuidString: idString)
            else {
                completionHandler(Self.error("missing profile_id in providerConfiguration"))
                return
            }
            let keychain = Self.daemonKeychain(conf: conf)
            Self.forgetDeletedProfiles(options: options, log: log)
            if let optionKey = options?[TunnelStartOption.authKey] as? String,
               !optionKey.isEmpty {
                authKey = optionKey
                do {
                    try AuthKeyKeychain.persistDaemonSecret(
                        optionKey, for: profileID, client: keychain)
                } catch {
                    // The in-hand key still works for this session; only
                    // app-less restarts are affected. Log and continue.
                    os_log(
                        "could not persist auth key to the System keychain: %{public}@",
                        log: log, type: .error, error.localizedDescription)
                }
            } else {
                authKey = try AuthKeyKeychain.daemonSecret(for: profileID, client: keychain)
            }
            #else
            guard let passwordReference = proto.passwordReference else {
                completionHandler(Self.error("missing auth-key Keychain reference"))
                return
            }
            authKey = try AuthKeyKeychain.secret(for: passwordReference)
            #endif
        } catch {
            completionHandler(Self.error("failed to load auth key: \(error.localizedDescription)"))
            return
        }
        let relayURLs = conf["relay_urls"] as? [String] ?? []
        // The optional shared relay token is a Keychain secret (like auth_key),
        // not a providerConfiguration value. Load it only when custom relays are
        // configured; a missing item is a normal "no token" result.
        let relayAuthToken = Self.loadRelayAuthToken(
            conf: conf, options: options, relayURLs: relayURLs, log: log)
        let routes = conf["routes"] as? [String] ?? []
        let routes6 = conf["routes6"] as? [String] ?? []
        #if os(iOS)
        let dnsServers = conf["dns_servers"] as? [String] ?? []
        let dnsMatchDomains = conf["dns_match_domains"] as? [String] ?? []
        #else
        // macOS deliberately leaves the system's DNS configuration untouched.
        let dnsServers: [String] = []
        let dnsMatchDomains: [String] = []
        #endif

        // Build the FFI config JSON. routes/routes6 are forwarded so the core can
        // compute which server underlay addresses overlap and must be excluded.
        var configDict: [String: Any] = [
            "server_node_id": serverNodeID,
            "server_fingerprint": serverFingerprint,
            "auth_key": authKey,
            "relay_urls": relayURLs,
            "routes": routes,
            "routes6": routes6,
        ]
        // The relay token is only valid with custom relays; forward it only then
        // (the core rejects a token supplied without relay URLs).
        if let relayAuthToken, !relayAuthToken.isEmpty, !relayURLs.isEmpty {
            configDict["relay_auth_token"] = relayAuthToken
        }
        // Like the token, QUIC address discovery is a custom-relay setting the
        // core rejects with the default relays, whichever value it has.
        if !relayURLs.isEmpty {
            configDict["relay_quic_addr_discovery"] =
                conf[ProviderConfigKey.relayQuicAddrDiscovery] as? Bool ?? true
        }
        #if os(iOS)
        // An open session is never quiet: keepalives of its paths and of the
        // relay wake the radio every few seconds. While nothing uses the
        // tunnel the core closes it, and opens it again on the next packet.
        configDict["suspend_when_idle"] = true
        #endif
        guard
            let configData = try? JSONSerialization.data(withJSONObject: configDict),
            let configStr = String(data: configData, encoding: .utf8)
        else {
            completionHandler(Self.error("failed to encode config JSON"))
            return
        }

        // ezvpn_connect blocks until connect + handshake succeed or fail for
        // good, retrying while the server is unreachable. Run it off the
        // provider's calling queue: blocking that queue would also block
        // delivery of stopTunnel, whose ezvpn_connect_cancel is what ends the
        // retries of a connect to an offline server.
        let params = StartParams(configStr: configStr, routes: routes, routes6: routes6,
                                 dnsServers: dnsServers, dnsMatchDomains: dnsMatchDomains)
        workQueue.async { self.lastStart = params }
        DispatchQueue.global(qos: .userInitiated).async {
            self.connectAndStart(params, completionHandler: completionHandler)
        }
    }

    /// The blocking half of `startTunnel`: connect + handshake via the Rust
    /// core, then apply tunnel settings. Runs on a background queue.
    private func connectAndStart(
        _ params: StartParams,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let configStr = params.configStr
        let routes = params.routes
        let routes6 = params.routes6
        let dnsServers = params.dnsServers
        let dnsMatchDomains = params.dnsMatchDomains
        // ezvpn_connect: connect + handshake, retried while the server is
        // unreachable until it succeeds, fails for good, or `connectCancel`
        // is cancelled. Result/error JSON lands in `buf`.
        let cancel = ezvpn_connect_cancel_new()
        workQueue.sync {
            connectCancel = cancel
            // A stop that already ran found no cancel to end.
            if stopRequested { ezvpn_connect_cancel(cancel) }
        }
        var buf = [CChar](repeating: 0, count: 4096)
        let handle = configStr.withCString { cstr in
            ezvpn_connect(cstr, cancel, &buf, buf.count)
        }
        workQueue.sync {
            if connectCancel == cancel { connectCancel = nil }
            ezvpn_connect_cancel_free(cancel)
        }
        let resultStr = String(cString: buf)

        guard let handle else {
            // A stop during the connect cancels it: not a failure.
            if workQueue.sync(execute: { stopRequested }) {
                os_log("connect cancelled by a stop", log: log, type: .info)
                completionHandler(Self.error("tunnel stopped during connect"))
                return
            }
            os_log("ezvpn_connect failed: %{public}@", log: log, type: .error, resultStr)
            completionHandler(Self.error("connect failed: \(resultStr)"))
            return
        }
        // `handle` is stored into `self.handle` only once all validation below
        // has passed (just before setTunnelNetworkSettings), so these pre-flight
        // error paths only need to stop the local handle. All access to
        // `self.handle` is confined to `workQueue`, like the rest of the
        // session state, so stopTunnel and the async completion below can never race into a
        // double `ezvpn_stop` (which would double-free the handle). A stop that
        // arrived while the connect was in flight is caught via `stopRequested`
        // on `workQueue` below.
        os_log("handshake result: %{public}@", log: log, type: .info, resultStr)

        guard
            let data = resultStr.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let mtu = obj["mtu"] as? Int
        else {
            ezvpn_stop(handle)
            completionHandler(Self.error("bad network config: \(resultStr)"))
            return
        }

        // Per-family fields are present only for assigned families (null otherwise).
        let v4ip = obj["assigned_ip"] as? String
        let v4mask = obj["netmask"] as? String
        let v4gw = obj["gateway"] as? String
        let v6ip = obj["assigned_ip6"] as? String
        let v6prefix = obj["prefix_len6"] as? Int
        let v6gw = obj["gateway6"] as? String
        let excluded = obj["excluded_routes"] as? [String] ?? []
        let excluded6 = obj["excluded_routes6"] as? [String] ?? []

        // Tunnel needs a remote-address label; any assigned gateway works.
        guard let remoteAddr = v4gw ?? v6gw else {
            ezvpn_stop(handle)
            completionHandler(Self.error("no gateway in network config: \(resultStr)"))
            return
        }

        // Configure the tunnel interface. Only the configured prefixes are
        // routed through us (everything for a full tunnel, 0.0.0.0/0 or ::/0,
        // installed as its /1 halves so the physical network keeps its DNS; see
        // expandDefaultRoutes); overlapping relay and server underlay addresses
        // are carved back out via excludedRoutes; everything else stays off.
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: remoteAddr)

        // User route lists are optional: the server advertises a host mask
        // (/32, /128), so the assigned address is on-link to itself only and the
        // gateway is routed explicitly as a host route (see ipv4/ipv6
        // InterfaceRoutes). That keeps the server side of the tunnel (e.g.
        // 10.124.0.1) reachable with no configuration. Extra routes widen the
        // split tunnel. Routes for a family the server did not assign can't be
        // applied — warn so it isn't silently ignored.
        if let v4ip, let v4mask {
            let ipv4 = NEIPv4Settings(addresses: [v4ip], subnetMasks: [v4mask])
            ipv4.includedRoutes = Self.ipv4InterfaceRoutes(ip: v4ip, mask: v4mask, gateway: v4gw)
                + expandDefaultRoutes(routes, family: AF_INET).compactMap { Self.ipv4Route($0) }
            ipv4.excludedRoutes = excluded.compactMap { Self.ipv4Route($0) }
            settings.ipv4Settings = ipv4
        } else if !routes.isEmpty {
            os_log("ignoring %d IPv4 route(s): server assigned no IPv4 address",
                   log: log, type: .info, routes.count)
        }
        if let v6ip, let v6prefix {
            let ipv6 = NEIPv6Settings(
                addresses: [v6ip], networkPrefixLengths: [NSNumber(value: v6prefix)])
            ipv6.includedRoutes = Self.ipv6InterfaceRoutes(ip: v6ip, prefix: v6prefix, gateway: v6gw)
                + expandDefaultRoutes(routes6, family: AF_INET6).compactMap { Self.ipv6Route($0) }
            ipv6.excludedRoutes = excluded6.compactMap { Self.ipv6Route($0) }
            settings.ipv6Settings = ipv6
        } else if !routes6.isEmpty {
            os_log("ignoring %d IPv6 route(s): server assigned no IPv6 address",
                   log: log, type: .info, routes6.count)
        }
        settings.mtu = NSNumber(value: mtu)

        #if os(iOS)
        // iOS ignores installed DNS-settings profiles while a VPN is active,
        // making tunnel DNS the only reliable conditional-forwarding path.
        if !dnsServers.isEmpty {
            let dns = NEDNSSettings(servers: dnsServers)
            // The empty string matches every name. Left unset, a split tunnel's
            // servers would get no queries at all.
            dns.matchDomains = dnsMatchDomains.isEmpty ? [""] : dnsMatchDomains
            // Route-only: match domains must not double as search suffixes.
            dns.matchDomainsNoSearch = true
            settings.dnsSettings = dns
            // A server no tunnel route covers is answered (or not) by the
            // underlying network — usually a misconfiguration for a private
            // resolver, but legitimate for a public one, so warn instead of
            // refusing to start.
            let outside = dnsServersOutsideRoutes(
                servers: dnsServers,
                routes: (settings.ipv4Settings?.includedRoutes ?? []).map(Self.cidrString),
                routes6: (settings.ipv6Settings?.includedRoutes ?? []).map(Self.cidrString))
            if !outside.isEmpty {
                os_log("DNS server(s) %{public}@ not covered by any tunnel route",
                       log: log, type: .error, outside.joined(separator: ", "))
            }
        } else if !dnsMatchDomains.isEmpty {
            os_log("ignoring %d DNS match domain(s): no DNS servers configured",
                   log: log, type: .info, dnsMatchDomains.count)
        }
        #endif

        // Publish the handle so stopTunnel can find it, then keep every further
        // touch of it on workQueue. If stopTunnel already ran while the connect
        // was in flight, it has completed with nothing to stop — tear down the
        // fresh handle here instead of proceeding with a dead session.
        workQueue.async {
            if self.stopRequested {
                ezvpn_stop(handle)
                completionHandler(Self.error("tunnel stopped during connect"))
                return
            }
            self.handle = handle
            self.applySettingsAndRun(settings, completionHandler: completionHandler)
        }
    }

    /// Apply the tunnel network settings and hand the utun fd to the Rust data
    /// loop. Called on `workQueue` with `self.handle` already published; the
    /// settings are applied synchronously (see `applyNetworkSettings`), so
    /// nothing else on `workQueue` runs in between.
    private func applySettingsAndRun(
        _ settings: NEPacketTunnelNetworkSettings,
        completionHandler: @escaping (Error?) -> Void
    ) {
        guard let handle else {
            completionHandler(Self.error("tunnel stopped during setup"))
            return
        }
        // A tunnel that starts, or a session replaced (`reconnectAfresh`), on a
        // network a split-tunnel route overlaps comes up on standby.
        activeSettings = settings
        let conflict = currentConflict()
        standbyReason = conflict
        let target = currentTargetSettings(settings)
        if let error = applyNetworkSettings(target) {
            os_log("setTunnelNetworkSettings failed: %{public}@",
                   log: log, type: .error, error.localizedDescription)
            ezvpn_stop(handle)
            self.handle = nil
            completionHandler(error)
            return
        }
        appliedSettings = target

        guard let fd = tunnelFileDescriptor else {
            ezvpn_stop(handle)
            self.handle = nil
            completionHandler(Self.error("could not locate utun fd"))
            return
        }

        // The library reconnects a lost session in place and reports
        // progress through handleTunnelEvent. `self` outlives the
        // handle: the provider lives as long as the extension process,
        // and no event is delivered after ezvpn_stop.
        let rc = ezvpn_run(handle, fd, Self.tunnelEventCallback,
                           Unmanaged.passUnretained(self).toOpaque())
        if rc != 0 {
            ezvpn_stop(handle)
            self.handle = nil
            completionHandler(Self.error("ezvpn_run failed (rc=\(rc))"))
            return
        }
        os_log("tunnel running on fd %d", log: log, type: .info, fd)
        if let conflict {
            os_log("standing by: %{public}@", log: log, type: .error, conflict)
            suspendSoon()
        }
        // Its first update re-checks the network, which may have changed since
        // the check above.
        if networkMonitor == nil { startNetworkMonitor() }
        completionHandler(nil)
        // After the completion: a start on standby shows as reasserting only
        // once the OS has it connected.
        updateReasserting()
    }

    /// The settings the interface should carry now: `active` while the tunnel
    /// routes, their standby form while a route overlaps the network.
    private func currentTargetSettings(
        _ active: NEPacketTunnelNetworkSettings
    ) -> NEPacketTunnelNetworkSettings {
        standbyReason == nil ? active : Self.standbySettings(from: active)
    }

    /// Apply `settings` and wait until the system has taken them, as
    /// WireGuardAdapter does: blocking `workQueue` meanwhile keeps every change
    /// to the interface in queue order, so a standby that begins while a
    /// session is being set up, or ends right after it began, can never land
    /// out of order. `setTunnelNetworkSettings` sometimes never calls back;
    /// after 5 s this goes on as if it had succeeded, and should it report a
    /// failure later, the tunnel is cancelled then: what the interface carries
    /// is no longer known. Runs on `workQueue`.
    private func applyNetworkSettings(_ settings: NEPacketTunnelNetworkSettings) -> Error? {
        final class Outcome: @unchecked Sendable {
            let lock = NSLock()
            var completed = false
            var timedOut = false
            var error: Error?
        }
        let outcome = Outcome()
        let done = DispatchSemaphore(value: 0)
        setTunnelNetworkSettings(settings) { [weak self] error in
            outcome.lock.lock()
            outcome.completed = true
            outcome.error = error
            let late = outcome.timedOut
            outcome.lock.unlock()
            done.signal()
            guard late, let error, let self else { return }
            self.workQueue.async {
                guard !self.stopRequested else { return }
                os_log("setTunnelNetworkSettings failed after the timeout: %{public}@",
                       log: self.log, type: .error, error.localizedDescription)
                self.cancel(with: error)
            }
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            outcome.lock.lock()
            defer { outcome.lock.unlock() }
            // It may have called back just after the wait gave up.
            if outcome.completed { return outcome.error }
            outcome.timedOut = true
            os_log("setTunnelNetworkSettings did not return within 5 s; going on",
                   log: log, type: .error)
            return nil
        }
        outcome.lock.lock()
        defer { outcome.lock.unlock() }
        return outcome.error
    }

    /// `active` with every route and the DNS settings taken out: the interface
    /// keeps its addresses and MTU, so the session goes on, but no traffic is
    /// routed into the tunnel.
    private static func standbySettings(
        from active: NEPacketTunnelNetworkSettings
    ) -> NEPacketTunnelNetworkSettings {
        let settings = NEPacketTunnelNetworkSettings(
            tunnelRemoteAddress: active.tunnelRemoteAddress)
        if let v4 = active.ipv4Settings {
            let ipv4 = NEIPv4Settings(addresses: v4.addresses, subnetMasks: v4.subnetMasks)
            ipv4.includedRoutes = []
            settings.ipv4Settings = ipv4
        }
        if let v6 = active.ipv6Settings {
            let ipv6 = NEIPv6Settings(
                addresses: v6.addresses, networkPrefixLengths: v6.networkPrefixLengths)
            ipv6.includedRoutes = []
            settings.ipv6Settings = ipv6
        }
        settings.mtu = active.mtu
        return settings
    }

    /// Snapshot of what is applied, for the app's debug UI (served via
    /// handleAppMessage). Built from the settings object itself so it reports
    /// the routes actually installed, not the ones requested; `standby` carries
    /// the overlap while the tunnel stands by.
    private static func runtimeSnapshot(
        _ settings: NEPacketTunnelNetworkSettings, standby: String?
    ) -> [String: Any] {
        var runtime: [String: Any] = [:]
        if let mtu = settings.mtu { runtime["mtu"] = mtu.intValue }
        if let ipv4 = settings.ipv4Settings {
            runtime["assigned_ip"] = ipv4.addresses.first
            runtime["included_routes"] = (ipv4.includedRoutes ?? []).map(Self.cidrString)
            runtime["bypass_routes"] = (ipv4.excludedRoutes ?? []).map(Self.cidrString)
        }
        if let ipv6 = settings.ipv6Settings {
            runtime["assigned_ip6"] = ipv6.addresses.first
            runtime["included_routes6"] = (ipv6.includedRoutes ?? []).map(Self.cidrString)
            runtime["bypass_routes6"] = (ipv6.excludedRoutes ?? []).map(Self.cidrString)
        }
        #if os(iOS)
        if let dns = settings.dnsSettings {
            runtime["dns_servers"] = dns.servers
            runtime["dns_match_domains"] = dns.matchDomains?.filter { !$0.isEmpty } ?? []
        }
        #endif
        if let standby { runtime["standby"] = standby }
        return runtime
    }

    /// Show the tunnel as reasserting while it carries no traffic: on standby,
    /// while the library reconnects a lost session, and while
    /// `reconnectAfresh` replaces it. Runs on `workQueue`.
    private func updateReasserting() {
        let wanted = standbyReason != nil || sessionReconnecting || replacingSession
        if reasserting != wanted { reasserting = wanted }
    }

    /// C trampoline for `ezvpn_run` events; runs on a library thread.
    private static let tunnelEventCallback: ezvpn_event_cb = { ctx, event, message in
        guard let ctx else { return }
        let provider = Unmanaged<PacketTunnelProvider>.fromOpaque(ctx).takeUnretainedValue()
        let text = message.map { String(cString: $0) }
        provider.workQueue.async { provider.handleTunnelEvent(event, message: text) }
    }

    /// React to the Rust loop's progress (runs on `workQueue`). A lost session
    /// is retried by the library; the OS shows it as reasserting meanwhile.
    private func handleTunnelEvent(_ event: Int32, message: String?) {
        guard handle != nil, !stopRequested else { return }
        switch event {
        case EZVPN_EVENT_RECONNECTING:
            os_log("session lost, reconnecting: %{public}@", log: log, type: .info,
                   message ?? "")
            sessionReconnecting = true
            updateReasserting()
        case EZVPN_EVENT_RECONNECTED:
            os_log("session reconnected", log: log, type: .info)
            sessionReconnecting = false
            updateReasserting()
        case EZVPN_EVENT_RECONFIGURE:
            os_log("server changed network settings, reconnecting afresh: %{public}@",
                   log: log, type: .info, message ?? "")
            reconnectAfresh()
        default:
            os_log("tunnel ended: %{public}@", log: log, type: .error,
                   message ?? "closed")
            cancel(with: Self.error(message ?? "The tunnel was closed."))
        }
    }

    /// Replace the session after a `RECONFIGURE`: stop the old handle, then run
    /// the start path again, which re-applies the new network settings to the
    /// same tunnel (in their standby form if a route overlaps the network by
    /// then). The old settings stay applied meanwhile, and standby goes on
    /// switching them. Runs on `workQueue`.
    private func reconnectAfresh() {
        guard let handle, let params = lastStart else { return }
        replacingSession = true
        sessionReconnecting = false
        updateReasserting()
        ezvpn_stop(handle)
        self.handle = nil
        DispatchQueue.global(qos: .userInitiated).async {
            self.connectAndStart(params) { [weak self] error in
                guard let self else { return }
                self.workQueue.async {
                    // Already ending: keep the reason it was cancelled with.
                    guard !self.stopRequested else { return }
                    self.replacingSession = false
                    if let error {
                        os_log("reconnect failed: %{public}@", log: self.log, type: .error,
                               error.localizedDescription)
                        self.cancel(with: error)
                    } else {
                        self.updateReasserting()
                    }
                }
            }
        }
    }

    /// End the tunnel from the provider's side: stop watching the network
    /// (teardown itself perturbs the path) and keep a reconnect in flight from
    /// publishing a new handle, then cancel through the OS, which calls
    /// `stopTunnel` for the actual teardown and surfaces `error` to the app
    /// through `fetchLastDisconnectError`. Runs on `workQueue`.
    private func cancel(with error: Error) {
        stopRequested = true
        ezvpn_connect_cancel(connectCancel)
        networkMonitor?.cancel()
        networkMonitor = nil
        cancelTunnelWithError(error)
    }

    /// Begin watching the physical network. Called on `workQueue` once the
    /// data loop is running; the monitor delivers its callbacks on `workQueue`
    /// too, so all state stays queue-confined.
    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path)
        }
        monitor.start(queue: workQueue)
        networkMonitor = monitor
    }

    /// Keep the tunnel across a change of the physical network, and put it on
    /// standby while the network's subnet overlaps a split-tunnel route (runs on
    /// `workQueue`): routing a subnet the device is on into the tunnel cuts off
    /// its hosts, the gateway carrying the tunnel's own traffic included.
    /// Standby withdraws the routes but not the tunnel, and the routes come
    /// back once no route overlaps. Checked on every update, since a network's
    /// addresses can arrive after the network itself, and also while
    /// `reconnectAfresh` is replacing the handle, since the old settings stay
    /// applied meanwhile.
    private func handlePathUpdate(_ path: Network.NWPath) {
        guard !stopRequested, let active = activeSettings else { return }
        os_log("network path: %{public}@", log: log, type: .info,
               Self.pathDescription(path))
        let conflict = currentConflict()
        guard conflict != standbyReason else { return }
        let wasStandby = standbyReason != nil
        standbyReason = conflict
        if let conflict {
            os_log("standing by: %{public}@", log: log, type: .error, conflict)
        } else {
            os_log("resuming: no route overlaps the network now", log: log, type: .info)
        }
        // A different overlap while already on standby changes only the reason.
        if wasStandby != (conflict != nil) {
            let target = currentTargetSettings(active)
            if let error = applyNetworkSettings(target) {
                os_log("setTunnelNetworkSettings failed: %{public}@",
                       log: log, type: .error, error.localizedDescription)
                cancel(with: error)
                return
            }
            appliedSettings = target
            if conflict != nil { suspendSoon() }
        }
        updateReasserting()
    }

    /// Tell the core that nobody is waiting for the tunnel, so that it suspends
    /// the session within seconds instead of after its idle time. The next
    /// packet into the tunnel resumes it. Without effect on macOS, whose
    /// sessions are not suspended. Runs on `workQueue`.
    private func suspendSoon() {
        if let handle { ezvpn_suspend(handle) }
    }

    #if os(iOS)
    /// The device is going to sleep. The core closes an unused session at once
    /// on the hint, but needs a moment to tell the server; one still in use is
    /// left alone, and if the sleep cuts it off, the server keeps its address.
    override func sleep(completionHandler: @escaping () -> Void) {
        workQueue.async { [self] in
            suspendSoon()
            workQueue.asyncAfter(deadline: .now() + 1, execute: completionHandler)
        }
    }
    #endif

    /// The overlap between the running profile's split-tunnel routes and the
    /// networks the device is on now, if any. Only the families the session has
    /// an address for count, as on the desktop: a route of another family is
    /// never installed. Runs on `workQueue`.
    private func currentConflict() -> String? {
        guard let lastStart, let active = activeSettings else { return nil }
        return splitTunnelConflict(
            routes: active.ipv4Settings == nil ? [] : lastStart.routes,
            routes6: active.ipv6Settings == nil ? [] : lastStart.routes6)
    }

    /// The physical network for the log: overall reachability plus the usable
    /// non-virtual interfaces (our own utun shows up in the path too).
    private static func pathDescription(_ path: Network.NWPath) -> String {
        let physical: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet]
        let interfaces = path.availableInterfaces
            .filter { physical.contains($0.type) }
            .map { "\($0.name)(\($0.type))" }
        return "\(path.status):\(interfaces.joined(separator: ","))"
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping () -> Void
    ) {
        os_log("stopTunnel: %d", log: log, type: .info, reason.rawValue)
        // Same shape as wireguard-apple's stopTunnel: stop the backend on the
        // work queue and signal completion only once it has returned, so the
        // OS removes the utun and its routes only after the data plane is
        // actually dead — not while the Rust side may still be writing.
        workQueue.async { [self] in
            // No handle yet means ezvpn_connect is still in flight on its
            // background queue; complete now and let the connect path tear its
            // handle down when it returns (see connectAndStart).
            stopRequested = true
            ezvpn_connect_cancel(connectCancel)
            networkMonitor?.cancel()
            networkMonitor = nil
            lastStart = nil
            if let handle {
                ezvpn_stop(handle)
                self.handle = nil
            }
            activeSettings = nil
            appliedSettings = nil
            standbyReason = nil
            os_log("tunnel stopped", log: log, type: .info)
            completionHandler()
        }
    }

    /// App <-> extension query channel, using the WireGuard app's protocol:
    /// a single byte selects the query. Byte 0 means "get runtime
    /// configuration" (the applied network config as JSON, with the overlap
    /// under `standby` while the tunnel stands by); byte 1 means
    /// "snapshot the live iroh connection path(s) and custom-relay health"
    /// (the `ezvpn_conn_path` JSON); byte 2 means "which build is this
    /// process" (this extension's `BundleVersion`, so the app can spot a stale
    /// extension the system has not replaced yet). Bytes 0 and 1 reply nil when
    /// no tunnel is running; byte 2 always answers.
    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: ((Data?) -> Void)? = nil
    ) {
        guard let completionHandler else { return }
        guard messageData.count == 1 else {
            completionHandler(nil)
            return
        }
        switch messageData[0] {
        case 0:
            workQueue.async { [self] in
                guard
                    handle != nil,
                    let appliedSettings,
                    let data = try? JSONSerialization.data(withJSONObject:
                        Self.runtimeSnapshot(appliedSettings, standby: standbyReason))
                else {
                    completionHandler(nil)
                    return
                }
                completionHandler(data)
            }
        case 1:
            workQueue.async { [self] in
                guard let handle else {
                    completionHandler(nil)
                    return
                }
                var buf = [CChar](repeating: 0, count: 4096)
                guard ezvpn_conn_path(handle, &buf, buf.count) == 1 else {
                    completionHandler(nil)
                    return
                }
                completionHandler(Data(String(cString: buf).utf8))
            }
        case 2:
            completionHandler(BundleVersion(infoDictionary: Bundle.main.infoDictionary)?.jsonData)
        default:
            completionHandler(nil)
        }
    }

    // MARK: - Helpers

    private static func error(_ message: String) -> NSError {
        NSError(domain: "ezvpn", code: 1,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Resolve the optional shared relay token for this connection, or nil.
    ///
    /// The token is a Keychain secret keyed by profile id under
    /// `AuthKeyKeychain.relayService`, mirroring the per-profile auth key:
    /// - iOS reads it by profile identity (the extension runs in a user context
    ///   with the shared access group; there is no second `passwordReference`).
    /// - macOS's root daemon cannot read the data-protection keychain, so an
    ///   app-initiated connect hands the token over in the start options and the
    ///   provider persists it in the System keychain; an app-less restart reads
    ///   that persisted copy. An app connect that carries no relay token clears
    ///   any stale System-keychain copy so a removed token does not linger. A
    ///   mock profile keeps that copy in memory instead (`daemonKeychain`).
    ///
    /// Returns nil when no custom relays are configured (the default relays never
    /// take a token) or when nothing is stored.
    private static func loadRelayAuthToken(
        conf: [String: Any],
        options: [String: NSObject]?,
        relayURLs: [String],
        log: OSLog
    ) -> String? {
        guard
            let idString = conf[ProviderConfigKey.profileID] as? String,
            let profileID = UUID(uuidString: idString)
        else { return nil }

        #if os(macOS)
        let keychain = daemonKeychain(conf: conf)
        if !relayURLs.isEmpty,
           let optionRelay = options?[TunnelStartOption.relayAuthToken] as? String,
           !optionRelay.isEmpty {
            do {
                try AuthKeyKeychain.persistDaemonSecret(
                    optionRelay, for: profileID,
                    service: AuthKeyKeychain.relayService, client: keychain)
            } catch {
                os_log(
                    "could not persist relay token to the System keychain: %{public}@",
                    log: log, type: .error, error.localizedDescription)
            }
            return optionRelay
        }
        if options?[TunnelStartOption.authKey] != nil {
            // App-initiated connect that carried no relay token (including when
            // relay URLs were cleared): drop any stale System-keychain copy so a
            // removed token does not linger. Runs regardless of relayURLs.
            try? AuthKeyKeychain.deleteDaemonSecret(
                for: profileID, service: AuthKeyKeychain.relayService, client: keychain)
            return nil
        }
        // App-less restart (no start options): use the persisted copy, but only
        // when custom relays are actually configured.
        guard !relayURLs.isEmpty else { return nil }
        return try? AuthKeyKeychain.daemonSecret(
            for: profileID, service: AuthKeyKeychain.relayService, client: keychain)
        #else
        guard !relayURLs.isEmpty else { return nil }
        return try? AuthKeyKeychain.secret(
            forProfileID: profileID, service: AuthKeyKeychain.relayService)
        #endif
    }

    /// Routes implied by the interface assignment itself. The server advertises
    /// a host mask (/32), so there is no on-link subnet to route — only the
    /// gateway host route, which is what makes the server end of the tunnel
    /// reachable with no user-configured routes. A real subnet mask (host bits
    /// present) additionally routes that on-link subnet; a route to the assigned
    /// address itself is never emitted (routing your own address is a no-op).
    private static func ipv4InterfaceRoutes(
        ip: String, mask: String, gateway: String?
    ) -> [NEIPv4Route] {
        guard let ipBits = ipv4Bits(ip), let maskBits = ipv4Bits(mask) else { return [] }
        var routes: [NEIPv4Route] = []
        // Skip the on-link subnet route under a host mask (/32): it would just be
        // a route to our own address.
        if maskBits != ~UInt32(0) {
            routes.append(NEIPv4Route(
                destinationAddress: ipv4String(ipBits & maskBits), subnetMask: mask))
        }
        if let gateway, let gwBits = ipv4Bits(gateway), gwBits & maskBits != ipBits & maskBits {
            routes.append(NEIPv4Route(
                destinationAddress: gateway, subnetMask: "255.255.255.255"))
        }
        return routes
    }

    /// IPv6 mirror of `ipv4InterfaceRoutes`.
    private static func ipv6InterfaceRoutes(
        ip: String, prefix: Int, gateway: String?
    ) -> [NEIPv6Route] {
        guard let network = ipv6Network(ip, prefix: prefix) else { return [] }
        var routes: [NEIPv6Route] = []
        // Skip the on-link subnet route under a host mask (/128): it would just
        // be a route to our own address.
        if prefix < 128 {
            routes.append(NEIPv6Route(
                destinationAddress: network, networkPrefixLength: NSNumber(value: prefix)))
        }
        if let gateway, ipv6Network(gateway, prefix: prefix) != network {
            routes.append(NEIPv6Route(
                destinationAddress: gateway, networkPrefixLength: 128))
        }
        return routes
    }

    /// Render an installed route back to CIDR text for the debug UI.
    private static func cidrString(_ route: NEIPv4Route) -> String {
        let prefix = ipv4Bits(route.destinationSubnetMask)?.nonzeroBitCount ?? 32
        return "\(route.destinationAddress)/\(prefix)"
    }

    private static func cidrString(_ route: NEIPv6Route) -> String {
        "\(route.destinationAddress)/\(route.destinationNetworkPrefixLength)"
    }

    /// Convert "10.0.0.0/8" into an NEIPv4Route.
    private static func ipv4Route(_ cidr: String) -> NEIPv4Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (0...32).contains(prefix) else {
            return nil
        }
        return NEIPv4Route(destinationAddress: String(parts[0]), subnetMask: ipv4Mask(prefix))
    }

    /// Convert "fd00::/64" into an NEIPv6Route.
    private static func ipv6Route(_ cidr: String) -> NEIPv6Route? {
        let parts = cidr.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]), (0...128).contains(prefix) else {
            return nil
        }
        return NEIPv6Route(
            destinationAddress: String(parts[0]), networkPrefixLength: NSNumber(value: prefix))
    }

    /// Locate the `utun` file descriptor the OS created for this tunnel.
    ///
    /// NetworkExtension does not hand the fd to us directly. On iOS and macOS,
    /// probe each open fd with the `UTUN_OPT_IFNAME` control-socket option and
    /// keep the one whose interface name starts with `utun`. The constants are
    /// hardcoded because the iOS SDK does not expose the required headers:
    ///   SYSPROTO_CONTROL = 2 (sys/sys_domain.h),
    ///   UTUN_OPT_IFNAME  = 2 (net/if_utun.h).
    private var tunnelFileDescriptor: Int32? {
        let sysprotoControl: Int32 = 2
        let utunOptIfname: Int32 = 2
        var nameBuf = [CChar](repeating: 0, count: 64)
        for fd: Int32 in 0...1024 {
            var len = socklen_t(nameBuf.count)
            let ret = getsockopt(fd, sysprotoControl, utunOptIfname, &nameBuf, &len)
            if ret == 0, String(cString: nameBuf).hasPrefix("utun") {
                return fd
            }
        }
        return nil
    }
}
