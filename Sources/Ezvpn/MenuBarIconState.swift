import NetworkExtension

/// Aggregate VPN state represented by the macOS menu-bar icon.
///
/// A reasserting session is still an established VPN that is recovering its
/// transport, so it retains the connected icon. A tunnel on standby reports
/// reasserting too but routes nothing, so it has its own icon: the outline
/// shield with pause bars. Connecting and disconnecting use the neutral icon
/// until the system reports a stable state.
enum MenuBarIconState: Equatable {
    case disconnected
    case standby
    case connected

    static func resolve(
        _ tunnels: [(status: NEVPNStatus, standingBy: Bool)]
    ) -> MenuBarIconState {
        if tunnels.contains(where: {
            ($0.status == .connected || $0.status == .reasserting) && !$0.standingBy
        }) {
            return .connected
        }
        return tunnels.contains(where: \.standingBy) ? .standby : .disconnected
    }

    var imageName: String {
        switch self {
        case .disconnected: "MenuBarIcon"
        case .standby: "MenuBarStandbyIcon"
        case .connected: "MenuBarConnectedIcon"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .disconnected: "ezvpn, disconnected"
        case .standby: "ezvpn, standby"
        case .connected: "ezvpn, connected"
        }
    }
}
