import SwiftUI

public struct QuickEntryView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var editorSession = UUID()
    @State private var confirmDiscard = false
    @Bindable var workspace: WorkspaceModel

    public init(workspace: WorkspaceModel) { self.workspace = workspace }

    private var draft: QuickEntryModel { workspace.capture }

    public var body: some View {
        @Bindable var draft = draft
        VStack(alignment: .leading, spacing: TraceSpacing.related) {
            TraceSectionHeading("Новая запись", symbol: "square.and.pencil", tint: .indigo)
            TraceMarkdownEditor(text: $draft.draft.body, label: "Текст новой записи",
                                minHeight: 114, focus: .constant(true),
                                accessibilityID: "quick-entry-text", placeholder: "Что нужно запомнить?",
                                onEscape: close)
                .id(editorSession)
                .disabled(draft.saving || draft.awaitingConfirmation)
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
        .traceSectionBackground()
        .frame(minWidth: 430, minHeight: 265)
        .onAppear { editorSession = UUID() }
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
