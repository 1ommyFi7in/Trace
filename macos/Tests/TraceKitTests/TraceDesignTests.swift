import XCTest
import ScreenCaptureKit
@testable import TraceKit

final class TraceDesignTests: XCTestCase {
    #if DEBUG
    func testCaptureRetryIsBoundedAndNeverRetriesDeniedAccess() {
        let transient = NSError(domain: SCStreamErrorDomain, code: -3811)
        let denied = NSError(domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
        XCTAssertTrue(SmokeWindowCapture.shouldRetry(transient, attempt: 0))
        XCTAssertFalse(SmokeWindowCapture.shouldRetry(transient, attempt: 0, elapsed: .seconds(2)))
        XCTAssertFalse(SmokeWindowCapture.shouldRetry(transient, attempt: 1))
        XCTAssertFalse(SmokeWindowCapture.shouldRetry(transient, attempt: SmokeWindowCapture.attempts - 1))
        XCTAssertFalse(SmokeWindowCapture.shouldRetry(denied, attempt: 0))
        XCTAssertTrue(SmokeWindowCapture.canRenderLocally(transient))
        XCTAssertFalse(SmokeWindowCapture.canRenderLocally(denied))
        XCTAssertFalse(SmokeWindowCapture.canRenderLocally(NSError(domain: NSCocoaErrorDomain, code: -3811)))
        XCTAssertFalse(SmokeWindowCapture.shouldRetry(NSError(domain: NSCocoaErrorDomain, code: -3811), attempt: 0))
    }
    #endif

    @MainActor
    func testDataCommandsRespectProfileAndBlockCompetingNavigation() async {
        for development in [true, false] {
            let client = CoreClient(executable: URL(fileURLWithPath: "/usr/bin/false"))
            let model = WorkspaceModel(client: client, isDevelopment: development, preferences: nil)
            for action in [WorkspaceDataAction.summary, .obsidian, .exportDatabase, .importDatabase] {
                model.section = .calendar
                model.presentDataAction(action)
                let available = !development || action == .exportDatabase || action == .importDatabase
                XCTAssertEqual(model.section, available ? .transfer : .calendar)
                XCTAssertEqual(model.dataAction, available ? action : nil)
            }
            model.importBusy = true
            model.section = .calendar
            model.presentDataAction(.exportDatabase)
            XCTAssertEqual(model.section, .transfer)
            XCTAssertEqual(model.dataAction, .importDatabase)
            XCTAssertFalse(model.canSwitchDatabase)
            XCTAssertFalse(model.canRefresh)
            model.importBusy = false
            model.section = .calendar
            XCTAssertNil(model.dataAction)
            await model.close()
        }
    }

    func testCommonNavigationContainsEachPublicDestinationOnce() {
        let destinations = WorkspaceSection.commonGroups.flatMap { $0 }
        XCTAssertEqual(Set(destinations), Set(WorkspaceSection.allCases.filter { $0 != .personal }))
        XCTAssertEqual(destinations.count, Set(destinations).count)
        XCTAssertEqual(destinations.compactMap { $0.navigationKey }, ["1", "3", "2"])
    }

    func testSidebarKeepsAllRowsVisibleBeforeShowingGroupsAndBrand() {
        let count = WorkspaceSection.commonGroups.flatMap { $0 }.count + 1
        for height: CGFloat in [380, 440, 580] {
            let layout = WorkspaceSidebarLayout(height: height)
            XCTAssertFalse(layout.showsGroups)
            XCTAssertFalse(layout.showsBrand)
            XCTAssertGreaterThanOrEqual(layout.compactRowHeight, 24)
            XCTAssertLessThanOrEqual(CGFloat(count) * layout.compactRowHeight + (layout.showsSearch ? 80 : 36), height)
        }
        XCTAssertEqual(WorkspaceSidebarLayout(height: 440).compactRowHeight, 28)
        XCTAssertTrue(WorkspaceSidebarLayout(height: 690).showsGroups)
        XCTAssertTrue(WorkspaceSidebarLayout(height: 740).showsBrand)
        XCTAssertFalse(WorkspaceSidebarLayout(height: 690, rowCount: count + 2).showsGroups)
    }

    func testCalendarTileUsesWorkdayTimeZone() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-01-01T01:00:00Z"))
        let utc = OverviewView.calendarParts(date, zone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        let newYork = OverviewView.calendarParts(date, zone: try XCTUnwrap(TimeZone(identifier: "America/New_York")))
        XCTAssertEqual(utc.day, "1")
        XCTAssertEqual(utc.weekday, "чт")
        XCTAssertEqual(newYork.day, "31")
        XCTAssertEqual(newYork.weekday, "ср")
    }

    func testCommandPaletteUsesOnlyPublicRoutesAndAvailableActions() {
        XCTAssertEqual(TracePaletteCommand.matching("  ПРОЕКТ ", canRefresh: true), [.section(.projects)])
        XCTAssertEqual(TracePaletteCommand.matching("личное", canRefresh: true), [])
        XCTAssertEqual(TracePaletteCommand.matching("подключение", canRefresh: false), [])
        XCTAssertEqual(TracePaletteCommand.matching("подключение", canRefresh: true), [.refresh])
    }

    func testNativeAndFallbackControlStyles() {
        XCTAssertEqual(TraceControlSurface.choose(nativeAvailable: true, reduceTransparency: false, increasedContrast: false),
                       .glass)
        XCTAssertEqual(TraceControlSurface.choose(nativeAvailable: false, reduceTransparency: false, increasedContrast: false),
                       .standard)
        XCTAssertEqual(TraceControlSurface.choose(nativeAvailable: true, reduceTransparency: true, increasedContrast: false),
                       .standard)
        XCTAssertEqual(TraceControlSurface.choose(nativeAvailable: true, reduceTransparency: false, increasedContrast: true),
                       .standard)
    }
}
