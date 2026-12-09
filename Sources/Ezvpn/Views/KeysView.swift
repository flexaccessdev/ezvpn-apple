import SwiftUI
#if os(iOS)
import UIKit
import UniformTypeIdentifiers
#else
import AppKit
#endif

/// The auth-key manager: the app's shared, named ML-DSA-87 keys, with generate,
/// import (paste a secret from another device), rename, copy, and delete.
/// Profiles pick one of these in the editor; a key's public key ID
/// ("mldsa87-id:…") goes in the server's authorized-clients file. Public
/// key IDs show unmasked (they are not secrets); secrets never render — export
/// copies straight to the clipboard, behind a confirmation.
///
/// The body is assembled from small pieces (`keyList`, `toolbarContent`, and
/// the two alert groups): one flat chain of every alert and dialog is more than
/// the SwiftUI type checker will take.
struct KeysView: View {
    @EnvironmentObject private var store: AuthKeyStore
    @Environment(\.dismiss) private var dismiss

    @State private var showingGenerate = false
    @State private var showingImport = false
    @State private var renameTarget: AuthKeyStore.Key?
    @State private var exportTarget: AuthKeyStore.Key?
    @State private var deleteTarget: AuthKeyStore.Key?
    @State private var nameField = ""
    @State private var secretField = ""
    @State private var errorMessage: String?
    @State private var showResetDialog = false

    var body: some View {
        resetDialog(keyActionDialogs(addKeyAlerts(keyList)))
    }

    @ViewBuilder
    private var keyList: some View {
        Group {
            if store.keys.isEmpty, let unread = store.unread {
                // Not "no auth keys": what is stored was not read.
                ContentUnavailableView {
                    Label("Auth keys not read", systemImage: "key.slash")
                } description: {
                    Text(unread.message)
                        .accessibilityIdentifier("keys.unread")
                } actions: {
                    if unread == .undecodable {
                        Button("Reset Key List…", role: .destructive) {
                            showResetDialog = true
                        }
                        .accessibilityIdentifier("keys.reset")
                    }
                }
            } else if store.keys.isEmpty {
                ContentUnavailableView {
                    Label("No auth keys", systemImage: "key")
                } description: {
                    Text(Self.emptyDescription)
                }
            } else {
                List {
                    // Some keys were read and one was not.
                    if let unread = store.unread {
                        Section {
                            Text(unread.message)
                                .font(.footnote)
                                .accessibilityIdentifier("keys.unread")
                        }
                    }
                    Section {
                        ForEach(store.keys) { key in
                            row(key)
                        }
                    } footer: {
                        Text(Self.listFooter)
                    }
                }
            }
        }
        .navigationTitle("Auth Keys")
        .inlineNavigationTitle()
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 380)
        #endif
        .toolbar { toolbarContent }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button {
                    nameField = ""
                    showingGenerate = true
                } label: {
                    Label("Generate New Key…", systemImage: "key")
                }
                Button {
                    nameField = ""
                    secretField = ""
                    showingImport = true
                } label: {
                    Label("Enter Existing Key…", systemImage: "square.and.arrow.down")
                }
            } label: {
                Label("Add key", systemImage: "plus")
            }
            // Refused anyway while the list is not the whole stored one.
            .disabled(!store.readInFull)
        }
        ToolbarItem(placement: .cancellationAction) {
            Button("Done") { dismiss() }
        }
    }

    /// The two "add a key" prompts.
    private func addKeyAlerts<Content: View>(_ content: Content) -> some View {
        content
            .alert("Name the new key", isPresented: $showingGenerate) {
                TextField("e.g. this mac", text: $nameField)
                Button("Generate") { generateKey() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Names only exist in this app's key list.")
            }
            .alert("Enter existing key", isPresented: $showingImport) {
                TextField("Name (e.g. work laptop)", text: $nameField)
                SecureField("mldsa87-sec:…", text: $secretField)
                Button("Add Key") { importKey() }
                Button("Cancel", role: .cancel) { secretField = "" }
            } message: {
                Text(Self.importHelp)
            }
    }

    /// Per-key actions (rename, copy the secret, delete) plus the shared error
    /// alert they report through.
    private func keyActionDialogs<Content: View>(_ content: Content) -> some View {
        content
            .alert(
                "Rename key", isPresented: presented($renameTarget), presenting: renameTarget
            ) { key in
                TextField("Name", text: $nameField)
                Button("Rename") {
                    if let error = store.rename(id: key.id, to: nameField) {
                        errorMessage = error.message
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("")
            }
            .confirmationDialog(
                "Copy the secret key?",
                isPresented: presented($exportTarget),
                titleVisibility: .visible,
                presenting: exportTarget
            ) { key in
                Button("Copy Secret Key") { Clipboard.copy(key.secret, isSecret: true) }
            } message: { key in
                Text("Anyone holding the secret key can connect as \"\(key.name)\". "
                    + "Paste it into another device's key import.")
            }
            .confirmationDialog(
                "Delete this key?",
                isPresented: presented($deleteTarget),
                titleVisibility: .visible,
                presenting: deleteTarget
            ) { key in
                Button("Delete \"\(key.name)\"", role: .destructive) {
                    if let error = store.delete(id: key.id) {
                        errorMessage = error.message
                    }
                }
            } message: { _ in
                Text(Self.deleteWarning)
            }
            .alert(
                "Can't do that", isPresented: presented($errorMessage), presenting: errorMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
    }

    /// Discarding a stored list that cannot be decoded: the one way to keep
    /// keys again, since the Keychain item outlives the app being deleted.
    private func resetDialog<Content: View>(_ content: Content) -> some View {
        content
            .confirmationDialog(
                "Reset the key list?",
                isPresented: $showResetDialog,
                titleVisibility: .visible
            ) {
                Button("Reset Key List", role: .destructive) {
                    if let error = store.reset() {
                        errorMessage = error.message
                    }
                }
            } message: {
                Text(Self.resetWarning)
            }
    }

    private func row(_ key: AuthKeyStore.Key) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.name)
                Text(key.publicKeyId)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 4)
            rowMenu(key)
        }
        .padding(.vertical, 2)
    }

    private func rowMenu(_ key: AuthKeyStore.Key) -> some View {
        Menu {
            Button {
                Clipboard.copy(key.publicKeyId)
            } label: {
                Label("Copy Public Key ID", systemImage: "doc.on.doc")
            }
            Button {
                exportTarget = key
            } label: {
                Label("Copy Secret Key…", systemImage: "square.and.arrow.up")
            }
            // Both are writes, refused while the list is not read in full.
            Button {
                nameField = key.name
                renameTarget = key
            } label: {
                Label("Rename…", systemImage: "pencil")
            }
            .disabled(!store.readInFull)
            Button(role: .destructive) {
                deleteTarget = key
            } label: {
                Label("Delete…", systemImage: "trash")
            }
            .disabled(!store.readInFull)
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("Actions for \(key.name)")
        }
        .buttonStyle(.borderless)
        .fixedSize()
    }

    private func generateKey() {
        guard let pair = AuthKey.generate() else {
            errorMessage = "Key generation failed."
            return
        }
        report(store.add(name: nameField, secret: pair.secretKey))
    }

    private func importKey() {
        let secret = secretField
        secretField = ""
        report(store.add(name: nameField, secret: secret))
    }

    private func report(_ result: Result<AuthKeyStore.Key, AuthKeyStore.ValidationError>) {
        if case .failure(let error) = result {
            errorMessage = error.message
        }
    }

    /// A presence binding for `.alert`/`.confirmationDialog(presenting:)`:
    /// true while the optional holds a value; dismissal clears it.
    private func presented<T>(_ target: Binding<T?>) -> Binding<Bool> {
        Binding(
            get: { target.wrappedValue != nil },
            set: { if !$0 { target.wrappedValue = nil } }
        )
    }

    private static let emptyDescription = """
        Generate a key (or paste one from another device), then add its \
        public key ID to the server's authorized_clients file.
        """

    private static let resetWarning = """
        What is stored can't be read as a key list, and is removed from this \
        device. Add your keys again afterwards: enter the ones exported \
        elsewhere, or generate new ones. Profiles already saved keep their own \
        copy of the key they use.
        """

    private static let listFooter = """
        A profile authenticates with the key it selects. Deleting a key here \
        doesn't disconnect profiles already saved with it — re-save a profile \
        to change the key it uses.
        """

    private static let importHelp = """
        Paste a secret key generated elsewhere — copied from another device, or \
        by "flexaccess-keys generate-client-key" — to reuse its identity.
        """

    private static let deleteWarning = """
        The secret key is removed from this device's key list. The server keeps \
        trusting this key until its public key ID is removed from the \
        authorized_clients file.
        """
}

/// The one clipboard call the key screen needs, per platform. Secrets are
/// copied with an expiry on iOS so the most sensitive thing the app holds
/// doesn't sit on a pasteboard every foregrounded app can read until something
/// else replaces it. macOS has no expiring pasteboard.
enum Clipboard {
    static func copy(_ value: String, isSecret: Bool = false) {
        #if os(iOS)
        if isSecret {
            UIPasteboard.general.setItems(
                [[UTType.utf8PlainText.identifier: value]],
                options: [.expirationDate: Date().addingTimeInterval(secretLifetime)])
        } else {
            UIPasteboard.general.string = value
        }
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #endif
    }

    /// Long enough to reach for the other device and paste, short enough that a
    /// forgotten copy doesn't linger.
    private static var secretLifetime: TimeInterval { 5 * 60 }
}
