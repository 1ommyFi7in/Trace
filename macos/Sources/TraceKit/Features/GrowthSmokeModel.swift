#if TRACE_RELEASE_SMOKE
import Foundation

extension ReleaseSmokeModel {
    public static func lockedGrowthResult(_ model: WorkspaceModel, id: UUID) -> Bool {
        let results = model.sharedSearch.items
        guard results.count == 1, let result = results.first else { return false }
        return result.type == .growth && result.id == id && result.title == "Заявка на Т-Рост"
            && result.subtitle.isEmpty && result.kind == nil && result.preview == nil
            && result.linkedCards.isEmpty && !result.completed
    }

    public static func growthLocked(_ model: WorkspaceModel) -> Bool {
        let growth = model.growth
        return !growth.authenticated && growth.editor == nil && growth.items.isEmpty
            && growth.people.isEmpty
    }

    public static func growthSaved(_ model: WorkspaceModel, id: UUID, materials: String) -> Bool {
        let growth = model.growth
        guard growth.authenticated, growth.editor == nil, !growth.busy,
              let item = growth.items.first(where: { $0.id == id }) else { return false }
        return item.revision == 3 && item.materials == materials && item.materials.contains(GrowthRequest.template)
    }
}
#endif
