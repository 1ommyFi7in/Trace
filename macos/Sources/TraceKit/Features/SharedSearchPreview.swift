import SwiftUI

extension SharedSearchItem {
    var marker: String { type.rawValue + ":" + id.uuidString }

    var openTitle: String {
        switch type {
        case .entry: "Открыть запись"
        case .person: "Открыть человека"
        case .project: "Открыть проект"
        case .growth: "Подтвердить доступ"
        }
    }
}

struct SharedSearchPreview: View {
    @Environment(\.traceControlInk) private var controlInk
    let source: SharedSearchItem
    let selected: SharedSearchItem?
    let compact: Bool
    let select: (SharedSearchItem) -> Void
    let open: (SharedSearchItem) -> Void

    private var item: SharedSearchItem { selected ?? source }
    private var links: [SharedSearchItem] { item.linkedCards }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.editor, style: .continuous)
        ScrollView {
            VStack(alignment: .leading, spacing: compact ? 4 : TraceSpacing.inline) {
                if !compact {
                    Text("ПРЕДПРОСМОТР")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(TraceTheme.muted)
                        .accessibilityAddTraits(.isHeader)
                }
                Label(item.typeLabel, systemImage: item.style.symbol)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(controlInk)
                    .lineLimit(1)
                Text(verbatim: item.preview?.text ?? item.title)
                    .font(compact ? .headline : .system(size: 21, weight: .semibold))
                    .lineLimit(compact ? 1 : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(item.preview?.text ?? item.title)
                if selected != nil {
                    Text("Связь с «\(source.title)»")
                        .font(.callout)
                        .foregroundStyle(TraceTheme.muted)
                        .lineLimit(2)
                } else if !item.subtitle.isEmpty && (!compact || links.isEmpty) {
                    Text(verbatim: item.subtitle)
                        .font(.callout)
                        .foregroundStyle(TraceTheme.muted)
                        .lineLimit(2)
                }
                if !links.isEmpty {
                    if !compact {
                        Text(item.type == .entry ? "Связи этой записи" : "Связанные сущности")
                            .font(.callout)
                            .foregroundStyle(TraceTheme.muted)
                    }
                    chips
                }
                if !compact {
                    Button(item.openTitle, systemImage: "return") { open(item) }
                        .traceAction(primary: true)
                        .smokeRenderedLabel("shared-search-open:" + item.marker)
                }
            }
            .padding(compact ? TraceSpacing.inline : TraceSpacing.related)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .id(item.key)
        .background(TraceTheme.canvas, in: shape)
        .overlay { shape.strokeBorder(TraceTheme.line).allowsHitTesting(false) }
        .accessibilityIdentifier("shared-search-preview:" + item.marker)
        .smokeRenderedLabel("shared-search-preview:" + item.marker)
    }

    private var chips: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(links, id: \.key) { card in
                    Button { select(card) } label: {
                        Label(card.title, systemImage: card.style.symbol)
                            .lineLimit(1)
                            .frame(maxWidth: compact ? 180 : 128)
                    }
                    .font(.caption)
                    .traceAction()
                    .help(card.title)
                    .accessibilityLabel("Предпросмотр: " + card.typeLabel + ", " + card.title)
                    .smokeRenderedLabel("shared-search-chip:" + card.marker)
                }
            }
        }
        .scrollIndicators(.hidden)
    }
}
