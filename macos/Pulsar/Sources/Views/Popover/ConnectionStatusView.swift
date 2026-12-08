import SwiftUI

struct ConnectionStatusView: View {
    let status: ConnectionStatus

    var body: some View {
        HStack(spacing: 4) {
        Circle()
            .fill(status.color)
            .frame(width: 8, height: 8)
            .shadow(color: status.color.opacity(0.6), radius: 4)
            .animation(.easeInOut(duration: 0.4), value: status)
            .help(status.label)
            Text(status.label).font(.caption2)
        }.accessibilityLabel("Daemon: " + status.label)
    }
}
