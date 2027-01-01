import AppKit
import CryptoKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

private struct ImportRequest: Encodable {
    let kind: String
    var workspace: String?
    var database: String?
    var fingerprint: String?
    var sourceId: String?
    var source: String?
    var project: String?
    var timeZone: String?
    var meetingDate: String?
    var aliases: [String: String]?
    var owners: [String: String]?
    var choices: [String: String]?
    var createMissing: Bool?
    var `private`: Bool?
    var vault: String?
    var tasks: Bool?
    var attachments: Bool?
    var catalogs: Bool?
}

private struct ImportResponse: Decodable {
    struct Project: Identifiable, Decodable {
        let id: String
        let title: String
    }

    struct Plan: Decodable {
        struct Participant: Decodable {
            let name: String
            let status: String
            let candidates: [String]
        }

        struct Action: Decodable {
            let line: Int
            let body: String
            let owner: String
            let ownerId: String?
            let status: String
            let dueAt: String?
            let problems: [String]
            let candidates: [String]
        }

        struct Record: Identifiable, Decodable {
            let id: String
            let body: String
        }

        struct Match: Identifiable, Decodable {
            let line: Int
            let id: String
            let body: String
            let dueAt: String?
            let canUpdate: Bool
        }

        struct ReviewHint: Decodable {
            let line: Int
            let text: String
            let reason: String
        }

        struct Issue: Decodable {
            let line: Int?
            let message: String
        }

        struct Person: Identifiable, Decodable {
            let id: String
            let name: String
            let archivedAt: String?
        }

        let attendees: [Participant]
        let actions: [Action]
        let people: [Person]
        let pendingPeople: [Person]
        let project: Project?
        let topics: [String]
        let decisions: [Record]
        let previous: [Record]
        let matches: [Match]
        let issues: [Issue]
        let reviewHints: [ReviewHint]?

        func owner(_ action: Action) -> String {
            if action.status == "self" { return "Я" }
            if let id = action.ownerId, let person = people.first(where: { $0.id == id }) { return person.name }
            return action.owner.isEmpty ? "Не указан" : action.owner
        }

        func validChoices(_ choices: [String: String]) -> [String: String] {
            let options = Dictionary(grouping: matches, by: \.line)
            return choices.filter { key, choice in
                guard let line = Int(key), let matches = options[line] else { return false }
                return choice == "skip" || choice == "create"
                    || matches.contains { $0.canUpdate && "update:" + $0.id == choice }
            }
        }
    }

    let status: String
    let message: String?
    let fingerprint: String?
    let projects: [Project]?
    let lines: [String]?
    let plan: Plan?
}

extension WorkspaceModel {
    public func runImport(_ request: Data) async throws -> Data {
        guard canSwitchDatabase, let profile = hello?.profile else { throw CoreClientError.busy }
        importBusy = true
        let result: Result<Data, Error>
        do {
            result = .success(try await client.runImport(request, profile: profile))
        } catch {
            result = .failure(error)
        }
        importBusy = false
        await refresh()
        // A failed reply can follow a committed write or a partially created directory.
        if case .failure = result {
            importDidFinish()
        } else if let data = try? result.get(),
                  let reply = try? JSONDecoder().decode(ImportResponse.self, from: data),
                  reply.status == "applied" || reply.status == "error" {
            importDidFinish()
        }
        return try result.get()
    }

    func startLocalDatabase() async -> String? {
        let upgrading = healthProblem?.code == "DB_UPGRADE_REQUIRED"
        do {
            let request = try JSONEncoder().encode(ImportRequest(kind: "start"))
            let data = try await runImport(request)
            let reply = try JSONDecoder().decode(ImportResponse.self, from: data)
            if reply.status == "applied", canExport { return nil }
            return reply.message ?? (upgrading
                ? "Не удалось подтвердить обновление. Проверьте подключение перед повтором."
                : "База запущена, но Orbit пока не может подключиться.")
        } catch {
            return upgrading
                ? "Не удалось обновить базу. Проверьте Docker, свободное место и доступность резервных копий."
                : "Не удалось запустить базу. Проверьте Python 3.9+, Docker и состав приложения."
        }
    }
}

struct ImportWizard: View {
    @Environment(\.traceControlInk) private var controlInk
    let model: WorkspaceModel
    let summary: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var projects: [ImportResponse.Project] = []
    @State private var project = ""
    @State private var source = ""
    @State private var sourceFocused = true
    @State private var sourceId = ""
    @State private var vault: URL?
    @State private var personal = false
    @State private var createMissing = false
    @State private var tasks = false
    @State private var attachments = false
    @State private var catalogs = false
    @State private var aliases: [String: String] = [:]
    @State private var owners: [String: String] = [:]
    @State private var choices: [String: String] = [:]
    @State private var dropTargeted = false
    @State private var meetingDate: Date?
    @State private var showOptions = false
    @State private var showHints = false
    @State private var review: ImportResponse?
    @State private var approvedRequest: ImportRequest?
    @State private var error: String?
    @State private var running = false
    @State private var confirm = false

    private var title: String { summary ? "Импорт саммари встречи" : "Импорт из Obsidian" }
    private static let sourceLimit = 16 * 1024

    static func readSummary(_ url: URL) throws -> String {
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        guard info.st_size <= sourceLimit else { throw CocoaError(.fileReadTooLarge) }

        // The file may grow after fstat. Read at most one byte past the limit.
        var bytes = [UInt8](repeating: 0, count: sourceLimit + 1)
        var total = 0
        while total < bytes.count {
            let count = bytes.withUnsafeMutableBytes { buffer in
                Darwin.read(descriptor, buffer.baseAddress?.advanced(by: total), buffer.count - total)
            }
            if count == 0 { break }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw CocoaError(.fileReadUnknown) }
            total += count
        }
        guard total <= sourceLimit else { throw CocoaError(.fileReadTooLarge) }
        guard let text = String(bytes: bytes.prefix(total), encoding: .utf8) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return text
    }

    private static func sourceProblem(_ text: String) -> String? {
        if text.utf8.count > sourceLimit { return "Саммари превышает 16 КиБ. Сократите текст." }
        if text.utf8.contains(0) { return "Удалите нулевые байты из саммари." }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Введите текст саммари." }
        return nil
    }

    private var visibleError: String? {
        if let error { return error }
        guard summary, review == nil, !source.isEmpty else { return nil }
        return Self.sourceProblem(source)
    }

    private var ready: Bool {
        summary ? !projects.isEmpty && Self.sourceProblem(source) == nil : vault != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title).font(.system(size: 23, weight: .semibold)).tracking(-0.5)
                        .accessibilityAddTraits(.isHeader)
                        .smokeRenderedLabel(title)
                    Spacer()
                    if summary && review == nil {
                        Button("Загрузить файл…", systemImage: "doc", action: pickSource)
                            .help("Открыть текст или Markdown в UTF-8 до 16 КиБ")
                            .disabled(running)
                    }
                }
                if summary && review == nil {
                    dropArea
                }
                if let visibleError {
                    TraceNotice(message: visibleError, symbol: "exclamationmark.triangle")
                        .accessibilityIdentifier("import-error")
                }
            }
            .padding(TraceSpacing.section)
            .background(TraceTheme.paper)
            Divider()
            Group {
                if summary, let review, let plan = review.plan {
                    analysis(plan, applied: review.status == "applied")
                } else {
                    Form {
                        if let review {
                            preview(review)
                        } else {
                            if summary { meetingFields } else { vaultFields }
                            DisclosureGroup("Ключ для повторного импорта") {
                                TextField("Ключ источника", text: $sourceId, prompt: Text("Автоматически"))
                                Text("При повторном импорте используйте тот же ключ. Он связывает записи с источником.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .traceForm()
                }
            }
            .disabled(running)
            Divider()
            HStack {
                if running {
                    ProgressView().controlSize(.small)
                    Text(approvedRequest == nil ? "Проверяем данные…" : "Сохраняем данные…")
                }
                Spacer()
                if review?.status == "applied" {
                    Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Отменить") { dismiss() }.keyboardShortcut(.cancelAction)
                        .smokeRenderedLabel("import-cancel")
                    if let review {
                        Button(review.plan?.reviewHints?.isEmpty == false ? "К тексту" : "Назад") {
                            resetPreview()
                            if summary { sourceFocused = true }
                        }
                        .help(summary ? "Вернуться к редактированию исходного текста" : "Вернуться к параметрам импорта")
                        .smokeRenderedLabel(summary ? "analysis-edit" : nil)
                        if review.status == "preview", approvedRequest != nil {
                            Button("Импортировать…") { confirm = true }
                                .keyboardShortcut(.defaultAction)
                                .accessibilityIdentifier("import-confirm")
                                .smokeRenderedLabel("import-confirm")
                        } else {
                            Button("Проверить снова") { checkPlan() }
                                .keyboardShortcut(.defaultAction)
                                .smokeRenderedLabel(summary ? "analysis-recheck" : nil)
                        }
                    } else {
                        Button("Предпросмотр") { checkPlan() }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!ready)
                            .accessibilityIdentifier("import-preview")
                            .smokeRenderedLabel("Предпросмотр")
                    }
                }
            }
            .disabled(running)
            .padding(TraceSpacing.panel)
            .background(TraceTheme.paper)
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 440, idealHeight: 540)
        .interactiveDismissDisabled(running)
        .confirmationDialog("Импортировать проверенные данные?", isPresented: $confirm) {
            Button("Импортировать") {
                guard let request = approvedRequest else { return }
                execute(request)
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            if summary {
                Text("Orbit повторно проверит данные и сохранит встречу, решения и выбранные поручения. Новые общие карточки участников сохраняются отдельно.")
            } else {
                Text("Orbit проверит источник и базу ещё раз и создаст резервную копию перед записью.")
            }
        }
        .task {
            if summary { loadProjects() }
        }
        .onChange(of: project) { clearSelections() }
        .onChange(of: personal) {
            if personal { createMissing = false }
            clearSelections()
        }
        .onChange(of: createMissing) { clearSelections() }
        .onChange(of: sourceId) { if summary { clearSelections() } }
        .onChange(of: meetingDate) {
            // A different deadline may change which previous actions can be updated.
            choices = [:]
            confirm = false
            resetPreview()
        }
    }

    private var dropArea: some View {
        let shape = RoundedRectangle(cornerRadius: TraceRadius.control, style: .continuous)
        return Label("Вставьте расшифровку ниже или перетащите сюда один файл .md или .txt в UTF-8 до 16 КиБ.",
                     systemImage: "square.and.arrow.down")
            .font(.callout)
            .foregroundStyle(dropTargeted ? controlInk : TraceTheme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(TraceSpacing.related)
            .background(dropTargeted ? controlInk.opacity(0.16) : TraceTheme.canvas, in: shape)
            .overlay(shape.strokeBorder(dropTargeted ? controlInk : TraceTheme.line,
                                        style: StrokeStyle(lineWidth: 1, dash: [5, 3])))
            .contentShape(Rectangle())
            .dropDestination(for: URL.self) { urls, _ in
                guard !running, review == nil else { return false }
                guard urls.count == 1, let url = urls.first else {
                    error = "Перетащите один файл за раз."
                    return false
                }
                return loadSummary(url)
            } isTargeted: { dropTargeted = $0 && !running }
    }

    private var projectPicker: some View {
        Picker("Проект", selection: $project) {
            Text("Определить по тексту").tag("")
            ForEach(projects) { item in
                Text(item.title).tag(item.id)
            }
        }
        .smokeRenderedLabel(projects.isEmpty || running ? "import-no-projects" : "import-project")
    }

    @ViewBuilder private var meetingFields: some View {
        Section {
            projectPicker
            if projects.isEmpty && !running {
                Button("Обновить проекты") { loadProjects() }
                Text("Для встречи нужен активный проект.").foregroundStyle(.secondary)
            }
            LabeledContent("Видимость") {
                TraceSegments("Видимость", selection: $personal, values: [false, true]) {
                    $0 ? "Личная" : "Общая"
                }
            }
            if !personal {
                Toggle("Создать недостающие карточки участников", isOn: $createMissing)
            }
            meetingOptions
            TraceMarkdownEditor(text: $source, label: "Текст саммари", minHeight: 82, compact: true,
                                focus: $sourceFocused, accessibilityID: "import-summary-text",
                                placeholder: "Обсудили проект «Маяк».\nМарина Волкова: проверю отчёт завтра.")
                .accessibilityHint("Markdown, текст UTF-8 до 16 КиБ")
                .onChange(of: source) { clearSelections() }
            LabeledContent("Часовой пояс", value: model.focus.calendarZone.identifier)
        }
    }

    private var meetingOptions: some View {
        DisclosureGroup(isExpanded: $showOptions) {
            TraceChoiceRow {
                Toggle("Указать дату встречи", isOn: Binding(
                    get: { meetingDate != nil },
                    set: { meetingDate = $0 ? Date() : nil }
                ))
                .toggleStyle(.checkbox)
                .fixedSize()
                .smokeRenderedLabel("analysis-date-enable")
                if let date = Binding($meetingDate) {
                    DatePicker("Дата встречи", selection: date, displayedComponents: .date)
                        .labelsHidden()
                        .environment(\.calendar, Calendar(identifier: .gregorian))
                        .environment(\.timeZone, model.focus.calendarZone)
                        .smokeRenderedLabel("analysis-date")
                }
            }
            Text("Orbit рассчитает сроки «сегодня» и «завтра» от указанной даты. Дата встречи в календаре не изменится.")
                .font(.callout)
                .foregroundStyle(TraceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        } label: {
            Text("Дополнительные параметры")
                .smokeRenderedLabel("analysis-options")
        }
        .disclosureGroupStyle(ImportDisclosureStyle())
    }

    private func dateKey(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = model.focus.calendarZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    @ViewBuilder private var vaultFields: some View {
        Section("Хранилище") {
            Button("Выбрать папку…", systemImage: "folder", action: pickSource)
            if let vault {
                Text(vault.path).textSelection(.enabled)
            }
            Text("Заметки, задачи и вложения будут личными. Перед записью Orbit сохранит копию базы.")
                .foregroundStyle(.secondary)
        }
        Section("Что перенести вместе с заметками") {
            Toggle("Задачи из списков с флажками", isOn: $tasks)
            Toggle("Связанные вложения", isOn: $attachments)
            Toggle("Создать общие карточки людей и проектов", isOn: $catalogs)
        }
    }

    @ViewBuilder private func preview(_ result: ImportResponse) -> some View {
        Section(result.status == "applied" ? "Данные сохранены" : "Предпросмотр") {
            ForEach(Array((result.lines ?? []).enumerated()), id: \.offset) { _, line in
                Text(line).textSelection(.enabled)
            }
            if result.status == "applied" && !summary {
                Text("Копия базы до импорта сохранена в папке Backups профиля Orbit.")
            }
        }
    }

    private typealias Plan = ImportResponse.Plan

    private func analysis(_ plan: Plan, applied: Bool) -> some View {
        let matches = Dictionary(grouping: plan.matches, by: \.line)
        return ScrollView {
            VStack(alignment: .leading, spacing: TraceSpacing.related) {
                overview(plan, applied: applied)
                if !applied, let hints = plan.reviewHints, !hints.isEmpty {
                    manualReview(hints)
                }
                if !applied, !matches.isEmpty {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        Label("Похожие поручения", systemImage: "square.on.square")
                            .font(.headline)
                            .foregroundStyle(TraceTheme.warning)
                            .accessibilityAddTraits(.isHeader)
                            .smokeRenderedLabel("analysis-match")
                        ForEach(matches.keys.sorted(), id: \.self) { line in
                            matchPicker(plan, line: line, matches: matches[line] ?? [])
                        }
                    }
                    .tracePanel()
                }
                if !applied, !plan.issues.isEmpty {
                    VStack(alignment: .leading, spacing: TraceSpacing.inline) {
                        Label("Нужно уточнить", systemImage: "exclamationmark.triangle")
                            .font(.headline)
                            .foregroundStyle(TraceTheme.warning)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(plan.issues.indices, id: \.self) { index in
                            let issue = plan.issues[index]
                            let prefix = issue.line.map { "Строка \($0) · " } ?? ""
                            Text(prefix + issue.message)
                        }
                        ForEach(plan.attendees.indices, id: \.self) { index in
                            let attendee = plan.attendees[index]
                            if attendee.status == "ambiguous" {
                                Picker(attendee.name, selection: choice($aliases, key: attendee.name)) {
                                    Text("Уточните участника").tag("")
                                    candidates(in: plan, ids: attendee.candidates)
                                }
                            }
                        }
                    }
                    .tracePanel()
                }
                if !plan.actions.isEmpty {
                    VStack(alignment: .leading, spacing: TraceSpacing.related) {
                        Label("Поручения", systemImage: "checklist")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(plan.actions, id: \.line) { action in
                            actionRow(action, plan: plan, applied: applied)
                            if action.line != plan.actions.last?.line { Divider() }
                        }
                    }
                    .tracePanel()
                }
            }
            .frame(maxWidth: TraceSpacing.readingWidth, alignment: .leading)
            .padding(TraceSpacing.panel)
            .frame(maxWidth: .infinity, alignment: .top)
        }
    }

    private func manualReview(_ hints: [Plan.ReviewHint]) -> some View {
        DisclosureGroup(isExpanded: $showHints) {
            Text("Фразы останутся в тексте встречи. Orbit не создаст по ним задач или решений. Чтобы уточнить формулировку, нажмите «К тексту».")
                .font(.callout)
                .foregroundStyle(TraceTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(hints.indices, id: \.self) { index in
                let hint = hints[index]
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Строка \(hint.line)").font(.caption.weight(.semibold))
                    Text(verbatim: hint.text).textSelection(.enabled)
                    Text(verbatim: hint.reason).font(.callout).foregroundStyle(TraceTheme.muted)
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .smokeRenderedLabel("analysis-hint:\(hint.line)")
            }
        } label: {
            Label("Проверить вручную · \(hints.count)", systemImage: "text.magnifyingglass")
                .font(.headline)
                .foregroundStyle(TraceTheme.warning)
                .smokeRenderedLabel("analysis-hints")
        }
        .disclosureGroupStyle(ImportDisclosureStyle())
        .tracePanel(padding: TraceSpacing.related)
    }

    private func overview(_ plan: Plan, applied: Bool) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(alignment: .firstTextBaseline, spacing: TraceSpacing.related) {
                Label(plan.project?.title ?? "Укажите проект", systemImage: "folder")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                    .smokeRenderedLabel("analysis-project")
                Spacer(minLength: 0)
                Label(personal ? "Личная" : "Общая", systemImage: personal ? "lock" : "person.2")
                    .font(.caption).foregroundStyle(TraceTheme.muted)
            }
            if applied {
                Label("Данные сохранены", systemImage: "checkmark.circle")
                    .foregroundStyle(TraceTheme.ocean)
            } else if plan.project == nil {
                projectPicker
            }
            if let meetingDate {
                Label("Сроки рассчитаны от \(dateKey(meetingDate)) · \(model.focus.calendarZone.identifier)", systemImage: "clock")
                    .font(.callout).foregroundStyle(TraceTheme.muted)
            }
            if !plan.attendees.isEmpty {
                let names = plan.attendees.map { entry in
                    let person = plan.people.first { entry.candidates.count == 1 && $0.id == entry.candidates.first }
                    return person?.name ?? entry.name
                }
                Text(names.joined(separator: " · ")).font(.callout).foregroundStyle(TraceTheme.muted)
            }
            if !plan.pendingPeople.isEmpty {
                let names = plan.pendingPeople.map(\.name).joined(separator: ", ")
                Text("Новые общие карточки · \(names)").foregroundStyle(TraceTheme.warning)
            }
            if !plan.topics.isEmpty {
                Label(plan.topics.joined(separator: " · "), systemImage: "number")
                    .accessibilityLabel("Темы. " + plan.topics.joined(separator: ", "))
                    .smokeRenderedLabel("analysis-topic")
            }
            if !plan.decisions.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(plan.decisions) { decision in
                        Label("Решение · \(decision.body)", systemImage: "checkmark.seal")
                            .textSelection(.enabled)
                    }
                }
                .smokeRenderedLabel("analysis-decision")
            }
            if !plan.previous.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(plan.previous) { previous in
                        let title = TraceMarkdown.plainTitle(previous.body, limit: 110) ?? "Встреча"
                        DisclosureGroup("Ранее по проекту · \(title)") {
                            Text(previous.body).font(.callout).textSelection(.enabled)
                        }
                    }
                }
                .smokeRenderedLabel("analysis-previous")
            }
        }
        .tracePanel()
    }

    private func matchPicker(_ plan: Plan, line: Int, matches: [Plan.Match]) -> some View {
        let action = plan.actions.first { $0.line == line }
        return VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            HStack(spacing: TraceSpacing.related) {
                Text("Строка \(line)").font(.body.weight(.medium))
                Spacer(minLength: 0)
                Picker("Как поступить со строкой \(line)", selection: choice($choices, key: String(line), resetMatches: false)) {
                    Text("Выберите действие").tag("")
                    Text("Пропустить").tag("skip")
                    Text("Создать отдельно").tag("create")
                    ForEach(matches.indices, id: \.self) { index in
                        if matches[index].canUpdate {
                            Text(matches.count > 1 ? "Обновить только срок № \(index + 1)" : "Обновить только срок")
                                .tag("update:" + matches[index].id)
                        }
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 250)
                .smokeRenderedLabel("analysis-choice:\(line)")
            }
            if let action {
                Text(action.body)
                Text(details(action, plan: plan)).font(.caption).foregroundStyle(controlInk)
            }
            ForEach(matches.indices, id: \.self) { index in
                let match = matches[index]
                let prefix = matches.count > 1 ? "№ \(index + 1)" : "В базе"
                let date = projectDisplayDate(match.dueAt, zone: model.focus.calendarZone) ?? "Без срока"
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(prefix) · \(date)").font(.caption.weight(.medium))
                    Text(TraceMarkdown.summary(match.body)).font(.callout)
                }
                .foregroundStyle(TraceTheme.muted)
            }
        }
    }

    private func details(_ action: Plan.Action, plan: Plan) -> String {
        let due = projectDisplayDate(action.dueAt, zone: model.focus.calendarZone) ?? "Без срока"
        return plan.owner(action) + " · " + due
    }

    private func actionRow(_ action: Plan.Action, plan: Plan, applied: Bool) -> some View {
        let key = String(action.line)
        return VStack(alignment: .leading, spacing: 5) {
            Text("Строка \(action.line) · \(details(action, plan: plan))")
                .font(.caption).foregroundStyle(TraceTheme.muted)
            Text(action.body).textSelection(.enabled)
            if let selection = choices[key] {
                let status = switch selection {
                case "skip": applied ? "Пропущено" : "Пропустить"
                case "create": applied ? "Создано отдельно" : "Создать отдельно"
                default: applied ? "Обновлён только срок" : "Обновить только срок"
                }
                Text(status).font(.callout).foregroundStyle(controlInk)
            }
            if !applied, !action.problems.isEmpty || owners[key] != nil {
                Picker("Исполнитель", selection: choice($owners, key: key)) {
                    Text("Определить по тексту").tag("")
                    Text("Я").tag("Я")
                    candidates(in: plan, ids: action.candidates)
                }
            }
        }
    }

    private func choice(_ dictionary: Binding<[String: String]>, key: String, resetMatches: Bool = true) -> Binding<String> {
        Binding {
            dictionary.wrappedValue[key] ?? ""
        } set: { value in
            guard dictionary.wrappedValue[key] != (value.isEmpty ? nil : value) else { return }
            dictionary.wrappedValue[key] = value.isEmpty ? nil : value
            if resetMatches { choices = [:] }
            approvedRequest = nil
            confirm = false
        }
    }

    private func candidates(in plan: ImportResponse.Plan, ids: [String]) -> some View {
        ForEach(plan.people.filter { ids.contains($0.id) && $0.archivedAt == nil }) { person in
            Text("\(person.name) · \(person.id.suffix(8))").tag(person.id)
        }
    }

    private func pickSource() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !summary
        panel.canChooseFiles = summary
        if summary {
            panel.resolvesAliases = false
            panel.allowedContentTypes = [.plainText, UTType(filenameExtension: "md") ?? .text]
        }
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            error = nil
            if summary {
                _ = loadSummary(url)
            } else {
                vault = url
                sourceId = ""
            }
        }
    }

    private func loadSummary(_ url: URL) -> Bool {
        guard url.isFileURL, ["md", "txt"].contains(url.pathExtension.lowercased()) else {
            error = "Выберите локальный файл .md или .txt."
            return false
        }
        do {
            let text = try Self.readSummary(url)
            if let problem = Self.sourceProblem(text) {
                error = problem
                return false
            }
            clearSelections()
            source = text
            sourceId = ""
            sourceFocused = true
            return true
        } catch CocoaError.fileReadTooLarge {
            error = "Выберите текст UTF-8 размером до 16 КиБ."
        } catch CocoaError.fileReadInapplicableStringEncoding {
            error = "Файл должен содержать текст в кодировке UTF-8."
        } catch {
            self.error = "Не удалось прочитать файл."
        }
        return false
    }

    private func clearSelections() {
        approvedRequest = nil
        confirm = false
        error = nil
        aliases = [:]
        owners = [:]
        choices = [:]
    }

    private func resetPreview() {
        showHints = false
        review = nil
        approvedRequest = nil
        error = nil
    }

    private func loadProjects() {
        execute(ImportRequest(kind: "projects"))
    }

    private func checkPlan() {
        approvedRequest = nil
        if !summary { resetPreview() }
        var request = ImportRequest(kind: summary ? "summary" : "obsidian")
        if summary {
            request.project = project
            request.source = source
            request.private = personal
            request.createMissing = !personal && createMissing
            request.timeZone = model.focus.calendarZone.identifier
            request.meetingDate = meetingDate.map(dateKey)
            request.aliases = aliases
            request.owners = owners
            request.choices = choices.isEmpty ? nil : choices
        } else {
            request.vault = vault?.path
            request.tasks = tasks
            request.attachments = attachments
            request.catalogs = catalogs
        }
        if sourceId.isEmpty {
            let identity = summary ? source : vault?.standardizedFileURL.path ?? ""
            request.sourceId = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
            if !summary { sourceId = request.sourceId ?? "" }
        } else {
            request.sourceId = sourceId
        }
        execute(request)
    }

    private func execute(_ input: ImportRequest) {
        guard !running else { return }
        guard case .connected(let health) = model.connection, let workspace = health.workspace,
              let database = health.database else {
            error = "Подключитесь к локальной базе и повторите."
            return
        }
        var request = input
        let scope = workspace.uuidString.lowercased()
        guard request.workspace == nil || (request.workspace == scope && request.database == database) else {
            resetPreview()
            error = "База изменилась. Откройте импорт заново."
            return
        }
        request.workspace = scope
        request.database = database
        running = true
        error = nil
        Task {
            defer { running = false }
            do {
                let data = try await model.runImport(JSONEncoder().encode(request))
                let reply = try JSONDecoder().decode(ImportResponse.self, from: data)
                if reply.status == "error" {
                    resetPreview()
                    error = reply.message ?? "Не удалось завершить импорт."
                } else if let list = reply.projects {
                    projects = list
                } else {
                    if reply.status == "blocked", let plan = reply.plan {
                        // A changed owner or deleted task must not leave a selection without an editable row.
                        choices = plan.validChoices(choices)
                    }
                    review = reply
                    if reply.status == "preview", let fingerprint = reply.fingerprint {
                        request.fingerprint = fingerprint
                        approvedRequest = request
                    } else {
                        approvedRequest = nil
                    }
                }
            } catch {
                resetPreview()
                if let problem = error as? CoreClientError, problem == .busy {
                    self.error = "Orbit выполняет другой запрос. Повторите через несколько секунд."
                } else {
                    self.error = "Не удалось завершить импорт. Проверьте Python 3.9+, подключение и данные перед повтором."
                }
            }
        }
    }
}

private struct ImportDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: TraceSpacing.inline) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: TraceSpacing.inline) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(TraceTheme.muted)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Развёрнуто" : "Свёрнуто")
            if configuration.isExpanded { configuration.content }
        }
    }
}
