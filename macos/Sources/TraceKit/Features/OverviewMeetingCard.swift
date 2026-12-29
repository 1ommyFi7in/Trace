import SwiftUI

struct OverviewMeetingCard: View {
    let item: OverviewMeeting
    let zone: TimeZone
    let compact: Bool
    let open: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.panel, style: .continuous)
        return TimelineView(.periodic(from: .now, by: 60)) { clock in
            VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                HStack(spacing: 8) {
                    Text(item.date >= clock.date ? "БЛИЖАЙШАЯ ВСТРЕЧА" : "ПОСЛЕДНЯЯ ВСТРЕЧА")
                        .font(.system(size: 11, weight: .semibold))
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.white.opacity(0.13), in: RoundedRectangle(cornerRadius: TraceRadius.badge))
                    let minutes = Int(ceil(item.date.timeIntervalSince(clock.date) / 60))
                    if minutes > 0 {
                        Text("через \(minutes) мин").font(.system(size: 11)).foregroundStyle(.white.opacity(0.8))
                    }
                }
                Text(TraceMarkdown.summary(item.meeting.title.isEmpty ? "Встреча" : item.meeting.title))
                    .font(.system(size: compact ? 21 : 26, weight: .semibold))
                    .tracking(-0.7)
                    .lineLimit(2)
                let metadata = [item.meeting.timeLabel(zone: zone), item.meeting.typeTitle, item.meeting.projectTitle]
                Text(metadata.compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(2)
                    .smokeRenderedLabel("overview-meeting-metadata")
                Button(action: open) {
                    Label(item.date >= clock.date ? "Открыть повестку" : "Открыть запись", systemImage: "arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).frame(height: 32)
                        .background(.white, in: RoundedRectangle(cornerRadius: TraceRadius.control))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, compact ? 14 : 22)
            .padding(.vertical, compact ? 12 : 18)
            .frame(maxWidth: .infinity, minHeight: compact ? 136 : 184, alignment: .leading)
            .background(alignment: .trailing) {
                orbits.frame(width: compact ? 148 : 206).opacity(compact ? 0.6 : 1)
                    .accessibilityHidden(true).allowsHitTesting(false)
            }
            .background(Color(white: 0.15))
            .clipShape(shape)
        }
    }

    static func time(_ date: Date, zone: TimeZone) -> String {
        MeetingTiming.label(start: date, minutes: nil, zone: zone)
    }

    private var orbits: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width - 50, y: size.height / 2 + 9)
            for radius: CGFloat in [47, 74, 102, 129] {
                let frame = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                context.stroke(Path(ellipseIn: frame), with: .color(.white.opacity(0.42 - radius / 520)), lineWidth: 1)
            }
            var axes = Path()
            axes.move(to: CGPoint(x: 0, y: center.y))
            axes.addLine(to: CGPoint(x: size.width, y: center.y))
            axes.move(to: CGPoint(x: center.x, y: 0))
            axes.addLine(to: CGPoint(x: center.x, y: size.height))
            context.stroke(axes, with: .color(.white.opacity(0.25)), lineWidth: 1)
            var ray = Path()
            ray.move(to: center)
            ray.addLine(to: CGPoint(x: center.x + 45, y: center.y - 56))
            context.stroke(ray, with: .color(.white.opacity(0.9)), lineWidth: 1)
            for point in [center, CGPoint(x: center.x + 29, y: center.y - 36),
                          CGPoint(x: center.x - 73, y: center.y + 10), CGPoint(x: center.x, y: center.y - 74)] {
                context.fill(Path(ellipseIn: CGRect(x: point.x - 3, y: point.y - 3, width: 6, height: 6)),
                             with: .color(.white))
            }
        }
        .allowsHitTesting(false)
    }
}
