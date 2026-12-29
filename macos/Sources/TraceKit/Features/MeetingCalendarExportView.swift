import AppKit
import SwiftUI
import UniformTypeIdentifiers

#if TRACE_RELEASE_SMOKE
@MainActor public enum CalendarExportSmoke {
    public static var destination: URL?
}
#endif

struct MeetingCalendarExportView: View {
    let day: MeetingCalendarExport
    let month: MeetingCalendarExport
    let date: String
    let monthName: String
    let dayFile: String
    let monthFile: String
    let isCurrent: () -> Bool
    let saved: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            Text("Экспорт в iCalendar").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("В файл .ics попадут только названия и время общих встреч с назначенной датой. Откройте файл в «Календаре», чтобы добавить события.")
                .foregroundStyle(TraceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            row(date, export: day, name: dayFile, marker: "calendar-export-day")
            Divider()
            row(monthName, export: month, name: monthFile, marker: "calendar-export-month")
            if let error { TraceNotice(message: error) }
            HStack {
                Spacer()
                Button("Закрыть") { dismiss() }.traceAction().keyboardShortcut(.cancelAction)
            }
        }
        .padding(TraceSpacing.section)
        .frame(width: 420)
    }

    private func row(_ title: String, export: MeetingCalendarExport, name: String, marker: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text("Встреч — \(export.count)").foregroundStyle(.secondary)
            }
            Spacer()
            Button("Сохранить .ics…", systemImage: "square.and.arrow.down") {
                chooseFile(export, name: name)
            }
            .traceAction(primary: true)
            .disabled(export.count == 0 || !isCurrent())
            .accessibilityLabel("Сохранить .ics за \(title)")
            .smokeRenderedLabel(marker)
        }
    }

    private func chooseFile(_ export: MeetingCalendarExport, name: String) {
        guard isCurrent() else { return }
        #if TRACE_RELEASE_SMOKE
        if let destination = CalendarExportSmoke.destination {
            save(export, to: destination)
            return
        }
        #endif
        let panel = NSSavePanel()
        panel.title = "Экспорт встреч"
        panel.allowedContentTypes = [UTType(filenameExtension: "ics") ?? .calendarEvent]
        panel.nameFieldStringValue = "Trace-\(name).ics"
        panel.begin { answer in
            guard answer == .OK, let url = panel.url else { return }
            save(export, to: url)
        }
    }

    private func save(_ export: MeetingCalendarExport, to url: URL) {
        guard isCurrent() else {
            error = "Календарь изменился. Откройте экспорт заново."
            return
        }
        do {
            try export.data(at: Date()).write(to: url, options: .atomic)
            saved("Сохранено встреч — \(export.count) · \(url.lastPathComponent)")
            dismiss()
        } catch {
            self.error = "Не удалось сохранить файл. Выберите другое место."
        }
    }
}
