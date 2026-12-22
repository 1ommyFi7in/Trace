import SwiftUI

struct ConnectionStatus: View {
    let state: WorkspaceModel.Connection

    private var presentation: (title: String, symbol: String, tint: Color) {
        switch state {
        case .waiting, .checking: ("Проверка подключения", "circle.dotted", .secondary)
        case .connected: ("Подключено", "checkmark.circle.fill", .green)
        case .unavailable: ("Хранилище недоступно", "exclamationmark.circle.fill", .orange)
        }
    }

    var body: some View {
        let status = presentation
        Label {
            Text(status.title)
        } icon: {
            Image(systemName: status.symbol).foregroundStyle(status.tint)
        }
        .font(.callout.weight(.medium))
        .accessibilityIdentifier("connection-status")
    }
}
