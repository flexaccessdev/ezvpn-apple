import SwiftUI
import NetworkExtension

/// Detail for one profile: connection status, live applied-routing state (from
/// the tunnel process), connect/disconnect, and edit/delete.
struct TunnelDetailView: View {
    @ObservedObject var tunnel: TunnelContainer
    @EnvironmentObject private var manager: TunnelsManager
    @EnvironmentObject private var authKeys: AuthKeyStore
    @Environment(\.dismiss) private var dismiss
    @State private var showingEdit = false
    @State private var showingConnPath = false
    @State private var confirmingDelete = false

    private var isConnecting: Bool {
        tunnel.status == .connecting
            || (tunnel.status == .reasserting && tunnel.standbyReason == nil)
            || tunnel.isWaiting || tunnel.isRestarting
    }

    /// The session is doing anything at all — connect is locked until it stops.
    private var isActive: Bool {
        tunnel.status.isInOperation || tunnel.isWaiting || tunnel.isRestarting || tunnel.isOnDemandArmed
    }

    var body: some View {
        Form {
            Section("Status") {
                HStack(spacing: 10) {
                    Circle()
                        .fill(tunnel.indicatorColor)
                        .frame(width: 10, height: 10)
                    Text(statusText)
                    Spacer()
                    if tunnel.status == .connected, let since = tunnel.connectedDate {
                        Text(since, style: .relative)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                if tunnel.lacksServerFingerprint {
                    Text(TunnelContainer.missingFingerprintNotice)
                        .foregroundStyle(.orange).font(.footnote)
                }
                if let reason = tunnel.standbyReason {
                    Text("Standing by: \(reason). The routes come back on their own once you leave that network.")
                        .foregroundStyle(.secondary).font(.footnote)
                }
                if let err = tunnel.lastError {
                    Text(err).foregroundStyle(.red).font(.footnote)
                }
            }

            // Live routing state reported by the tunnel process itself, so
            // what's on screen is what the interface actually got.
            if tunnel.status == .connected || tunnel.standbyReason != nil,
               let info = tunnel.runtimeInfo {
                Section {
                    if let ip = info.assignedIP {
                        RouteRow(title: "Assigned IPv4", values: [ip])
                    }
                    if let ip6 = info.assignedIP6 {
                        RouteRow(title: "Assigned IPv6", values: [ip6])
                    }
                    RouteRow(title: "Tunnel routes (IPv4)", values: info.includedRoutes)
                    RouteRow(title: "Tunnel routes (IPv6)", values: info.includedRoutes6)
                    RouteRow(title: "Bypass routes (IPv4)", values: info.bypassRoutes)
                    RouteRow(title: "Bypass routes (IPv6)", values: info.bypassRoutes6)
                    #if os(iOS)
                    if !info.dnsServers.isEmpty {
                        RouteRow(title: "DNS servers", values: info.dnsServers)
                        RouteRow(title: "DNS match domains",
                                 values: info.dnsMatchDomains.isEmpty
                                    ? ["all domains"] : info.dnsMatchDomains)
                    }
                    #endif
                } header: {
                    Text("Active routes")
                } footer: {
                    #if os(macOS)
                    Text("Bypass routes are server underlay/relay addresses excluded from the tunnel so its own transport is never captured. Use Refresh to update.")
                    #else
                    Text("Bypass routes are server underlay/relay addresses excluded from the tunnel so its own transport is never captured. Pull to refresh.")
                    #endif
                }

                // Debug readout of the live iroh path(s) (relay vs direct),
                // mirroring flextunnel-ios. Only offered while connected —
                // there is no path to show otherwise.
                Section {
                    Button("Connection path…") { showingConnPath = true }
                }
            }

            Section { connectButton }

            Section {
                Button("Edit") { showingEdit = true }
                    .disabled(isActive)
                Button("Delete Profile", role: .destructive) { confirmingDelete = true }
            }
        }
        .navigationTitle(tunnel.name)
        .inlineNavigationTitle()
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .refreshable { await tunnel.refreshRuntimeInfo() }
        #if os(macOS)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await tunnel.refreshRuntimeInfo() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }
        }
        #endif
        .sheet(isPresented: $showingEdit) {
            NavigationStack {
                TunnelEditView(mode: .edit(tunnel))
                    .environmentObject(authKeys)
            }
        }
        .sheet(isPresented: $showingConnPath) {
            ConnPathSheet { await tunnel.queryConnPaths() }
        }
        .confirmationDialog(
            "Delete \(tunnel.name)?", isPresented: $confirmingDelete, titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                Task {
                    try? await manager.remove(tunnel)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the VPN configuration from this device.")
        }
    }

    private var statusText: String {
        if tunnel.standbyReason != nil { return "Standby" }
        if tunnel.isDownOnDemand { return "On demand" }
        if tunnel.isWaiting { return "Waiting…" }
        if tunnel.isRestarting { return "Reconnecting…" }
        return tunnel.status.displayText
    }

    @ViewBuilder
    private var connectButton: some View {
        if isConnecting {
            HStack(spacing: 12) {
                ProgressView()
                Text(tunnel.isWaiting || tunnel.isRestarting || tunnel.status == .reasserting
                    ? "Reconnecting…" : "Connecting…")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { manager.startDeactivation(of: tunnel) }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } else if isActive {
            Button("Disconnect", role: .destructive) {
                manager.startDeactivation(of: tunnel)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            .disabled(tunnel.status == .disconnecting)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        } else {
            Button("Connect") {
                Task { await manager.startActivation(of: tunnel) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .frame(maxWidth: .infinity)
            .disabled(tunnel.lacksServerFingerprint)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }
}
