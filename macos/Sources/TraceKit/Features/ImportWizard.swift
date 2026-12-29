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
    var aliases: [String: String]?
    var owners: [String: String]?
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
            let problems: [String]
            let candidates: [String]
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
                : "База запущена, но Trace пока не может подключиться.")
        } catch {
            return upgrading
                ? "Не удалось обновить базу. Проверьте Docker, свободное место и доступность резервных копий."
                : "Не удалось запустить базу. Проверьте Python 3.9+, Docker и состав приложения."
        }
    }
}

struct ImportWizard: View {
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
        summary ? !project.isEmpty && Self.sourceProblem(source) == nil : vault != nil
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
                    Text("Вставьте текст встречи. Укажите участников по имени и каждое поручение с новой строки. Разбор выполняется на этом Mac.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let visibleError {
                    TraceNotice(message: visibleError, symbol: "exclamationmark.triangle")
                        .accessibilityIdentifier("import-error")
                }
            }
            .padding(TraceSpacing.section)
            .background(TraceTheme.paper)
            Divider()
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
                        Button("Назад") { resetPreview() }
                        if review.status == "preview" {
                            Button("Импортировать…") { confirm = true }
                                .keyboardShortcut(.defaultAction)
                                .accessibilityIdentifier("import-confirm")
                                .smokeRenderedLabel("import-confirm")
                        } else {
                            Button("Проверить снова") { checkPlan() }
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
                Text("Trace сохранит встречу и поручения. Новые общие карточки участников сохраняются отдельно.")
            } else {
                Text("Trace проверит источник и базу ещё раз и создаст резервную копию перед записью.")
            }
        }
        .task {
            if summary { loadProjects() }
        }
    }

    @ViewBuilder private var meetingFields: some View {
        Section {
            Picker("Проект", selection: $project) {
                Text("Выберите проект").tag("")
                ForEach(projects) { item in
                    Text(item.title).tag(item.id)
                }
            }
            .smokeRenderedLabel(projects.isEmpty || running ? "import-no-projects" : "import-project")
            if projects.isEmpty && !running {
                Button("Обновить проекты") { loadProjects() }
                Text("Для встречи нужен активный проект.").foregroundStyle(.secondary)
            }
            Picker("Видимость", selection: $personal) {
                Text("Общая").tag(false)
                Text("Личная").tag(true)
            }
            .pickerStyle(.segmented)
            if !personal {
                Toggle("Создать недостающие карточки участников", isOn: $createMissing)
            }
            TraceMarkdownEditor(text: $source, label: "Текст саммари", minHeight: 82, compact: true,
                                focus: $sourceFocused, accessibilityID: "import-summary-text",
                                placeholder: "Участники: Иван Петров\n## Действия\n- Иван: проверить отчёт")
                .accessibilityHint("Markdown, текст UTF-8 до 16 КиБ")
                .onChange(of: source) {
                    error = nil
                    aliases = [:]
                    owners = [:]
                }
            LabeledContent("Часовой пояс", value: model.focus.calendarZone.identifier)
        }
    }

    @ViewBuilder private var vaultFields: some View {
        Section("Хранилище") {
            Button("Выбрать папку…", systemImage: "folder", action: pickSource)
            if let vault {
                Text(vault.path).textSelection(.enabled)
            }
            Text("Заметки, задачи и вложения будут личными. Перед записью Trace сохранит копию базы.")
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
                Text("Копия базы до импорта сохранена в папке Backups профиля Trace.")
            }
            if let plan = result.plan, !plan.pendingPeople.isEmpty {
                Text("Новые общие карточки сохраняются отдельно от встречи.")
                    .foregroundStyle(.secondary)
            }
        }
        if result.status == "blocked", let plan = result.plan {
            if plan.attendees.contains(where: { $0.status == "ambiguous" }) ||
                plan.actions.contains(where: { !$0.problems.isEmpty }) {
                Section("Уточните участников и исполнителей") {
                    ForEach(Array(plan.attendees.enumerated()), id: \.offset) { _, attendee in
                        if attendee.status == "ambiguous" {
                            Picker(attendee.name, selection: choice($aliases, key: attendee.name)) {
                                Text("Уточните участника").tag("")
                                candidates(in: plan, ids: attendee.candidates)
                            }
                        }
                    }
                    ForEach(plan.actions, id: \.line) { action in
                        if !action.problems.isEmpty {
                            Picker("Строка \(action.line)", selection: choice($owners, key: String(action.line))) {
                                Text("Уточните исполнителя").tag("")
                                Text("Я").tag("Я")
                                candidates(in: plan, ids: action.candidates)
                            }
                        }
                    }
                }
            }
        }
    }

    private func choice(_ dictionary: Binding<[String: String]>, key: String) -> Binding<String> {
        Binding {
            dictionary.wrappedValue[key] ?? ""
        } set: { value in
            dictionary.wrappedValue[key] = value.isEmpty ? nil : value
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
                do {
                    let text = try Self.readSummary(url)
                    if let problem = Self.sourceProblem(text) {
                        error = problem
                        return
                    }
                    source = text
                    sourceFocused = true
                } catch CocoaError.fileReadTooLarge {
                    error = "Выберите текст UTF-8 размером до 16 КиБ."
                } catch CocoaError.fileReadInapplicableStringEncoding {
                    error = "Файл должен содержать текст в кодировке UTF-8."
                } catch {
                    self.error = "Не удалось прочитать файл."
                }
            } else {
                vault = url
            }
            sourceId = ""
        }
    }

    private func resetPreview() {
        review = nil
        approvedRequest = nil
        error = nil
    }

    private func loadProjects() {
        execute(ImportRequest(kind: "projects"))
    }

    private func checkPlan() {
        resetPreview()
        var request = ImportRequest(kind: summary ? "summary" : "obsidian")
        if summary {
            request.project = project
            request.source = source
            request.private = personal
            request.createMissing = !personal && createMissing
            request.timeZone = model.focus.calendarZone.identifier
            request.aliases = aliases
            request.owners = owners
        } else {
            request.vault = vault?.path
            request.tasks = tasks
            request.attachments = attachments
            request.catalogs = catalogs
        }
        if sourceId.isEmpty {
            let identity = summary ? source : vault?.standardizedFileURL.path ?? ""
            sourceId = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        request.sourceId = sourceId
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
                    self.error = "Trace выполняет другой запрос. Повторите через несколько секунд."
                } else {
                    self.error = "Не удалось завершить импорт. Проверьте Python 3.9+, подключение и данные перед повтором."
                }
            }
        }
    }
}
