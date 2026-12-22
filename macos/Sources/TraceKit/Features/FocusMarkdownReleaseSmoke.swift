#if TRACE_RELEASE_SMOKE
import Foundation

@MainActor
public enum FocusMarkdownReleaseSmoke {
    public static func useUTCDates(_ model: WorkspaceModel) {
        model.focus.zone = "UTC"
    }

    public static func quickDraftIsPrivate(_ model: WorkspaceModel) -> Bool {
        model.capture.draft.isPrivate
    }

    public static func relationshipOptionsLoaded(_ model: WorkspaceModel, project: String, person: String) -> Bool {
        model.focus.projects.contains { $0.title == project } && model.focus.people.contains { $0.name == person }
    }

    public static func ready(_ model: WorkspaceModel) -> Bool { !model.focus.busy }
}
#endif
