import SwiftUI

struct TracePageHeader<Actions: View>: View {
    @Environment(\.traceControlInk) private var controlInk
    let title: String
    let subtitle: String?
    let eyebrow: String?
    let smokePrefix: String?
    let actions: Actions

    init(title: String, subtitle: String? = nil, eyebrow: String? = nil,
         smokePrefix: String? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.subtitle = subtitle
        self.eyebrow = eyebrow
        self.smokePrefix = smokePrefix
        self.actions = actions()
    }

    init(title: String, subtitle: String? = nil, eyebrow: String? = nil,
         smokePrefix: String? = nil) where Actions == EmptyView {
        self.init(title: title, subtitle: subtitle, eyebrow: eyebrow, smokePrefix: smokePrefix) { EmptyView() }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: TraceSpacing.panel) {
                heading
                Spacer(minLength: 0)
                actionRow
            }
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                heading
                actionRow
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let eyebrow {
                Text(eyebrow)
                    .textCase(.uppercase)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(controlInk)
                    .smokeRenderedLabel(smokePrefix.map { $0 + "-date" })
            }
            Text(title)
                .font(.system(size: 36, weight: .semibold))
                .tracking(-1.4)
                .accessibilityAddTraits(.isHeader)
                .smokeRenderedLabel(smokePrefix.map { $0 + "-title" })
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(TraceTheme.muted)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var actionRow: some View {
        TraceChoiceRow { actions }
            .font(.system(size: 12, weight: .semibold))
    }
}
