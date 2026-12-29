import SwiftUI

public struct QuickEntryView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var editorSession = UUID()
    @State private var confirmDiscard = false
    @State private var templates: TemplateContext?
    @State private var insertedTemplate = false
    @Bindable var workspace: WorkspaceModel

    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    private var draft: QuickEntryModel { workspace.capture }

    private struct TemplateContext: Identifiable {
        let id = UUID()
        let scope: SharedSearchScope
    }

    var templateScope: SharedSearchScope? {
        guard !draft.saving, !draft.awaitingConfirmation, !workspace.transfer.busy,
              !workspace.importBusy else { return nil }
        return workspace.sharedSearchScope
    }

    public var body: some View {
        @Bindable var draft = draft
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            HStack {
                Text("Быстрая запись")
                    .font(.system(size: 23, weight: .semibold)).tracking(-0.5)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Шаблоны…", systemImage: "doc.on.doc") {
                    guard let scope = templateScope else { return }
                    templates = TemplateContext(scope: scope)
                }
                .traceAction()
                .disabled(templateScope == nil)
                .smokeRenderedLabel("quick-entry-templates")
            }
            Text("Пишите обычным языком или используйте Markdown.")
                .font(.callout)
                .foregroundStyle(TraceTheme.muted)
            Divider()
            TraceMarkdownEditor(text: $draft.draft.body, label: "Текст новой записи",
                                minHeight: 114, focus: .constant(true),
                                accessibilityID: "quick-entry-text", placeholder: "Завтра в 15:00 обсудить с командой запуск проекта",
                                onEscape: close)
                .id(editorSession)
                .disabled(draft.saving || draft.awaitingConfirmation)
            if let suggestion = draft.suggestion, suggestion.hasDetails {
                EntrySuggestionView(suggestion: suggestion, isPrivate: draft.draft.isPrivate,
                                    applied: draft.appliedSuggestion, timeZone: workspace.focus.calendarZone.identifier,
                                    apply: { choice in
                                        if suggestion == draft.suggestion { draft.applySuggestion(choice) }
                                    }, clear: draft.clearSuggestion)
                    .id(draft.parser?.generation)
                    .disabled(draft.saving || draft.awaitingConfirmation)
            } else if draft.parser?.failed == true && !draft.awaitingConfirmation {
                Text("Разбор недоступен. Можно сохранить текст.").font(.caption).foregroundStyle(.secondary)
            }
            if draft.draft.supportsEstimate {
                EntryEstimateField(text: $draft.draft.estimateText, marker: "quick-entry-estimate")
                    .disabled(draft.saving || draft.awaitingConfirmation)
            }
            if let error = draft.error {
                TraceNotice(message: error)
                    .accessibilityIdentifier("quick-entry-error")
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: TraceSpacing.related) {
                    privacy
                    Spacer(minLength: TraceSpacing.inline)
                    actions
                }
                VStack(alignment: .leading, spacing: TraceSpacing.related) {
                    privacy
                    actions
                }
            }
        }
        .padding(TraceSpacing.section)
        .background(TraceTheme.paper)
        .frame(minWidth: 430, minHeight: 265)
        .onAppear { editorSession = UUID() }
        // Проверка соединения и резервное копирование временно блокируют действия.
        // Закрываем редактор только после подтверждения смены хранилища.
        .onChange(of: workspace.lastKnownScope) { _, _ in templates = nil }
        .sheet(item: $templates, onDismiss: {
            if insertedTemplate {
                editorSession = UUID()
                insertedTemplate = false
            }
        }) { context in
            EntryTemplateLibrary(scope: context.scope, zone: workspace.focus.calendarZone,
                                 isCurrent: { context.scope == templateScope },
                                 insert: { template, date in
                                     guard context.scope == templateScope,
                                           let body = template.inserting(into: draft.draft, at: date,
                                                                         zone: workspace.focus.calendarZone)
                                     else { return false }
                                     draft.draft.body = body
                                     insertedTemplate = true
                                     return true
                                 })
        }
        .task(id: draft.parser?.generation) { await draft.parser?.parse() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            draft.setContext(scope: workspace.sharedSearchScope, timeZone: workspace.focus.calendarZone.identifier)
        }
        .onExitCommand(perform: close)
        .confirmationDialog("Отменить ввод и очистить черновик?", isPresented: $confirmDiscard) {
            Button("Очистить черновик", role: .destructive) {
                draft.discard()
                closeWindow()
            }
            Button("Продолжить ввод", role: .cancel) {}
        } message: {
            if draft.awaitingConfirmation {
                Text("Если запись успела сохраниться в хранилище, она там останется.")
            }
        }
    }

    private var privacy: some View {
        @Bindable var draft = draft
        return Toggle("Приватная запись", isOn: $draft.draft.isPrivate)
            .smokeRenderedLabel("quick-entry-private")
            .disabled(draft.saving || draft.awaitingConfirmation)
            .fixedSize()
    }

    private var actions: some View {
        HStack(spacing: TraceSpacing.inline) {
                Button("Закрыть", action: close).traceAction()
                Button(draft.awaitingConfirmation ? "Повторить" : "Сохранить") {
                    Task {
                        if await workspace.saveQuickEntry(), !draft.hasDraft {
                            closeWindow()
                        }
                    }
                }
                .traceAction(primary: true)
                .controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!draft.canSave || workspace.isChecking || workspace.transfer.busy
                          || workspace.switchingDatabase || workspace.importBusy)
                .accessibilityIdentifier("quick-entry-save")
        }
        .fixedSize()
    }

    private func close() {
        guard !draft.saving else { return }
        if draft.hasDraft {
            confirmDiscard = true
        } else {
            closeWindow()
        }
    }

    private func closeWindow() {
        editorSession = UUID()
        dismissWindow(id: "quick-entry")
    }
}
