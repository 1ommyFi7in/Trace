import SwiftUI

enum LocalListFilter {
    static func active(_ query: String) -> Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func includes(_ query: String, values: [String]) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || values.contains { $0.localizedStandardContains(query) }
    }
}

struct TraceListSearch: View {
    @Binding var query: String
    let label: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: TraceSpacing.inline) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(label, text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier(identifier)
                if LocalListFilter.active(query) {
                    Button("Очистить поиск", systemImage: "xmark.circle.fill") { query = "" }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help("Очистить поиск")
                }
            }
            if LocalListFilter.active(query) {
                Text("Поиск только среди загруженных")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
