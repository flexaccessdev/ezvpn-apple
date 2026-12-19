import SwiftUI
import TunnelCore

/// Add or edit a profile. Reuses the connection fields from the original single
/// screen and adds a required Name. Save validates the name (non-empty, unique)
/// and, on success, dismisses; validation/system errors show inline.
struct TunnelEditView: View {
    enum Mode {
        case add
        case edit(TunnelContainer)
    }

    let mode: Mode
    @EnvironmentObject private var manager: TunnelsManager
    @EnvironmentObject private var authKeys: AuthKeyStore
    @Environment(\.dismiss) private var dismiss

    @State private var form = TunnelProfileForm()
    @State private var error: String?
    @State private var saving = false
    @State private var didLoad = false
    @State private var showingKeys = false
    /// Set when the profile was saved with a key that has since been deleted
    /// from the key list, so the picker comes up empty on purpose.
    @State private var missingKeyNotice: String?

    /// The picker's row for no key picked.
    private var emptyKeyChoice: String {
        if !authKeys.keys.isEmpty { return "Choose a key…" }
        return authKeys.readInFull ? "No keys yet" : "Keys not read"
    }

    private var selectedKey: AuthKeyStore.Key? {
        authKeys.key(id: form.authKeyID)
    }

    private var isAdd: Bool {
        if case .add = mode { return true }
        return false
    }

    private var canSave: Bool {
        form.hasRequiredFields && !saving
    }

    var body: some View {
        Form {
            Section {
                LabeledField("Name") {
                    TextField("", text: $form.name)
                        .fieldStyle()
                }
                Toggle("Connect on demand", isOn: $form.connectOnDemand)
            } header: {
                Text("Profile")
            } footer: {
                Text("Once turned on, the tunnel stays on: it comes back after a restart or a network change until you turn it off.")
            }

            Section {
                LabeledField("Server node id") {
                    TextField("", text: $form.serverNodeID)
                        .fieldStyle()
                }
                LabeledField("Server key fingerprint", hint: "SHA384:…") {
                    TextField("", text: $form.serverFingerprint)
                        .fieldStyle()
                        .font(.body.monospaced())
                        .accessibilityLabel("Server key fingerprint")
                }
                LabeledField("Auth key") {
                    Picker("", selection: $form.authKeyID) {
                        Text(emptyKeyChoice).tag("")
                        ForEach(authKeys.keys) { key in
                            Text(key.name).tag(key.id)
                        }
                    }
                    .labelsHidden()
                }
                if let key = selectedKey {
                    LabeledField("Public key ID", hint: "put this on the server") {
                        // Show the ID's ends and copy the whole thing with
                        // the button, since selecting a truncated Text can't
                        // reach the middle.
                        HStack(alignment: .firstTextBaseline) {
                            Text(key.publicKeyId)
                                .font(.footnote.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("Copy") { Clipboard.copy(key.publicKeyId) }
                                .buttonStyle(.borderless)
                        }
                    }
                }
                if let missingKeyNotice {
                    Text(missingKeyNotice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                } else if let unread = authKeys.unread {
                    // Not "no keys yet": what is stored was not all read.
                    Text(unread.message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("Manage keys…") { showingKeys = true }
            } header: {
                Text("Server")
            } footer: {
                Text("The server logs its node id and key fingerprint at startup. This device connects only to a server that proves the key behind the fingerprint, and sends it neither this device's ML-DSA-87 public key and proof nor any VPN traffic until it has.")
            }

            Section {
                LabeledField("Relay URLs", hint: "comma-separated, optional") {
                    TextField("", text: $form.relayURLs)
                        .fieldStyle()
                }
                // Both settings only apply to custom relays. Each stays enabled
                // while it holds a non-default value with no relay URLs, so it
                // can be reset rather than being stuck behind a disabled control
                // that would fail validation on save.
                LabeledField("Relay token", hint: "optional, custom https:// or wss:// relays, or http:// on localhost") {
                    SecureField("", text: $form.relayAuthToken)
                        .fieldStyle()
                        .disabled(!form.hasCustomRelays && form.relayAuthToken.isEmpty)
                }
                Toggle("QUIC address discovery", isOn: $form.relayQuicAddrDiscovery)
                    .disabled(!form.hasCustomRelays && form.relayQuicAddrDiscovery)
            } header: {
                Text("Custom relays")
            } footer: {
                Text("Leave the relay URLs blank to use iroh's default relays. Otherwise list every relay the server is configured with: custom relays turn off address lookup, so the client finds the server only through these URLs, and the server may be homed on any of its relays. Turn QUIC address discovery off when the relays are behind a Cloudflare Tunnel or another HTTP-only front, which cannot serve it and otherwise delay each connect by up to 3 s. It applies to all the relays or none.")
            }

            Section {
                LabeledField("IPv4 routes", hint: "comma-separated, optional") {
                    TextField("", text: $form.routes)
                        .fieldStyle()
                }
            } header: {
                Text("Tunnel routes (IPv4 CIDRs)")
            } footer: {
                Text("The server gateway is always routed automatically; add CIDRs here to route more. 0.0.0.0/0 and ::/0 route all IPv4 or IPv6 traffic (full tunnel, experimental), each only if the server assigns that address family; the local network stays off the tunnel.")
            }

            Section("Tunnel routes (IPv6 CIDRs)") {
                LabeledField("IPv6 routes", hint: "comma-separated, optional") {
                    TextField("", text: $form.routes6)
                        .fieldStyle()
                }
            }

            #if os(iOS)
            Section {
                LabeledField("DNS servers", hint: "comma-separated IPs, optional") {
                    TextField("", text: $form.dnsServers)
                        .fieldStyle()
                }
                LabeledField("Match domains", hint: "comma-separated, optional") {
                    TextField("", text: $form.dnsMatchDomains)
                        .fieldStyle()
                }
            } header: {
                Text("Split DNS (conditional forwarding)")
            } footer: {
                Text("Names under the match domains resolve via these DNS servers through the tunnel; everything else keeps the network's normal DNS. Needed because iOS ignores installed DNS profiles while a VPN is connected. Servers should sit inside a tunnel route. Empty match domains send all DNS through the servers.")
            }
            #endif

            if let error {
                Section {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }
        }
        .navigationTitle(isAdd ? "New Profile" : "Edit Profile")
        .inlineNavigationTitle()
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
        #if os(macOS)
        .formStyle(.grouped)
        .frame(minWidth: 440, minHeight: 520)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await save() } }
                    .disabled(!canSave)
            }
        }
        .sheet(isPresented: $showingKeys) {
            NavigationStack {
                KeysView()
                    .environmentObject(authKeys)
            }
        }
        .onAppear(perform: loadIfNeeded)
    }

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard case .edit(let tunnel) = mode else { return }
        guard let profile = tunnel.profile else {
            error = "The saved VPN profile is malformed."
            return
        }
        form = TunnelProfileForm(
            profile: profile,
            relayAuthToken: tunnel.relayAuthToken() ?? ""
        )
        // The profile keeps its own copy of the secret, so a key deleted from
        // the list still connects — but there is nothing to preselect and
        // nothing to re-save with, so say so instead of showing an empty picker
        // with no explanation.
        if !form.authKeyID.isEmpty, selectedKey == nil {
            form.authKeyID = ""
            // While the list was not read in full the key may be stored all
            // the same, so it is not called gone.
            missingKeyNotice = authKeys.readInFull
                ? "The auth key this profile used is no longer in "
                    + "the key list. Pick a key before saving."
                : "The key list was not read in full, so the auth key this "
                    + "profile uses is not listed. Pick another key to save with, "
                    + "or leave the profile as it is."
        }
    }

    private func save() async {
        error = nil
        saving = true
        defer { saving = false }

        // Preserve the stable id on edit; mint a fresh one on add.
        let id: UUID
        if case .edit(let tunnel) = mode {
            id = tunnel.id
        } else {
            id = UUID()
        }

        do {
            #if os(iOS)
            let submission = try form.makeSubmission(id: id, includesDNS: true)
            #else
            let submission = try form.makeSubmission(id: id, includesDNS: false)
            #endif

            // The profile stores only the key's id; its secret is copied into
            // the profile's Keychain item so the tunnel can read it without the
            // key list.
            guard let key = authKeys.key(id: submission.profile.authKeyID) else {
                error = "Pick an auth key for this profile."
                return
            }

            switch mode {
            case .add:
                try await manager.add(
                    submission.profile,
                    authKey: key.secret,
                    relayAuthToken: submission.relayAuthToken
                )
            case .edit(let tunnel):
                try await manager.modify(
                    tunnel,
                    to: submission.profile,
                    authKey: key.secret,
                    relayAuthToken: submission.relayAuthToken
                )
            }
            dismiss()
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }
}
