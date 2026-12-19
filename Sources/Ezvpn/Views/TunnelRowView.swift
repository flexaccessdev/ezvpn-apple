import SwiftUI

/// One profile row: a status dot + name + status text (the navigable area), and
/// a trailing connect toggle. The `NavigationLink` and `Toggle` are siblings so
/// each handles its own taps (tapping the toggle connects; tapping the rest
/// navigates to the detail screen).
struct TunnelRowView: View {
    @ObservedObject var tunnel: TunnelContainer
    @EnvironmentObject private var manager: TunnelsManager

    var body: some View {
        HStack(spacing: 12) {
            NavigationLink(value: tunnel.id) {
                HStack(spacing: 10) {
                    Circle()
                        .fill(tunnel.indicatorColor)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tunnel.name)
                        if blockedByFingerprint {
                            Text(TunnelContainer.missingFingerprintNotice)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Text(statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    #if os(macOS)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                    #endif
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Toggle("", isOn: connectBinding)
                .labelsHidden()
                .toggleStyle(.switch)
                // On, but standing by: match the status dot.
                .tint(tunnel.standbyReason != nil ? tunnel.indicatorColor : nil)
                .disabled(tunnel.status == .disconnecting || blockedByFingerprint)
        }
    }

    /// Off, and can't be turned on until the profile has a fingerprint. A
    /// tunnel already running stays stoppable.
    private var blockedByFingerprint: Bool {
        !isOn && tunnel.lacksServerFingerprint
    }

    private var isOn: Bool {
        tunnel.status.isInOperation || tunnel.isWaiting || tunnel.isOnDemandArmed
    }

    private var connectBinding: Binding<Bool> {
        Binding(
            get: { isOn },
            set: { on in
                Task {
                    if on {
                        await manager.startActivation(of: tunnel)
                    } else {
                        manager.startDeactivation(of: tunnel)
                    }
                }
            }
        )
    }

    private var statusText: String {
        if tunnel.standbyReason != nil { return "Standby" }
        if tunnel.isDownOnDemand { return "On demand" }
        if tunnel.isWaiting { return "Waiting…" }
        if tunnel.isRestarting { return "Reconnecting…" }
        return tunnel.status.displayText
    }
}
