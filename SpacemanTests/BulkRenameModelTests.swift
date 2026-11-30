//
//  BulkRenameModelTests.swift
//  SpacemanTests
//

import XCTest
@testable import Spaceman

final class BulkRenameModelTests: XCTestCase {
    private var nameStore: SpaceNameStore!

    override func setUp() {
        super.setUp()
        let suite = "BulkRenameModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        nameStore = SpaceNameStore(defaults: defaults)
    }

    override func tearDown() {
        nameStore = nil
        super.tearDown()
    }

    private func makeSpaces(count: Int, current: Int = 2) -> [Space] {
        (1...count).map { idx in
            Space(
                displayID: "display-1",
                spaceID: "\(100 + idx)",
                spaceName: idx == 1 ? "Web" : "---",
                spaceNumber: idx,
                spaceLabel: "\(idx)",
                isCurrentSpace: idx == current,
                isFullScreen: false)
        }
    }

    func testInit_FocusesCurrentSpaceAndCleansPlaceholderNames() {
        let model = BulkRenameModel(spaces: makeSpaces(count: 4, current: 3))
        XCTAssertEqual(model.initialFocusSpaceID, "103")
        XCTAssertEqual(model.rows[0].name, "Web")
        XCTAssertEqual(model.rows[1].name, "")
        XCTAssertFalse(model.hasChanges)
    }

    func testApplyPreset_AppliesNamesAndOptionalColors() {
        let model = BulkRenameModel(spaces: makeSpaces(count: 6))
        let preset = BulkRenameModel.presets[0]

        model.applyPreset(preset, includeColors: true)

        XCTAssertEqual(model.rows.map(\.name), ["Web", "Dev", "Agents", "Comms", "Ops", "Scratch"])
        XCTAssertEqual(model.rows.compactMap(\.colorHex).count, 6)
        XCTAssertTrue(model.hasChanges)
        XCTAssertEqual(model.dirtyCount, 6)
    }

    func testParseQuickList_SupportsNewlinesAndSingleLineCommas() {
        XCTAssertEqual(
            BulkRenameModel.parseQuickList("Web\nDev\nAgents\n"),
            ["Web", "Dev", "Agents"])
        XCTAssertEqual(
            BulkRenameModel.parseQuickList("Web, Dev, Agents, Comms, Ops, Scratch"),
            ["Web", "Dev", "Agents", "Comms", "Ops", "Scratch"])
    }

    func testApplyQuickListText_UpdatesDesktopRowsAndSkipsFullScreen() {
        var spaces = makeSpaces(count: 3)
        spaces.insert(
            Space(
                displayID: "display-1",
                spaceID: "999",
                spaceName: "Safari",
                spaceNumber: 4,
                spaceLabel: "F1",
                isCurrentSpace: false,
                isFullScreen: true),
            at: 1)

        let model = BulkRenameModel(spaces: spaces)
        model.applyQuickListText("Web, Dev, Agents")

        XCTAssertEqual(model.rows[0].name, "Web")
        XCTAssertEqual(model.rows[1].name, "Safari")
        XCTAssertEqual(model.rows[2].name, "Dev")
        XCTAssertEqual(model.rows[3].name, "Agents")
    }

    func testCommit_UsesUpdateAndPreservesDisconnectedDisplaysAndCoordinates() {
        nameStore.save([
            "101": SpaceNameInfo(
                spaceNum: 1, spaceName: "Old1", spaceLabel: "1",
                displayUUID: "display-1", positionOnDisplay: 1,
                currentDisplayIndex: 1, currentSpaceNumber: 1),
            "102": SpaceNameInfo(
                spaceNum: 2, spaceName: "Old2", spaceLabel: "2",
                displayUUID: "display-1", positionOnDisplay: 2,
                currentDisplayIndex: 1, currentSpaceNumber: 2),
            "500": SpaceNameInfo(
                spaceNum: 1, spaceName: "External", spaceLabel: "1",
                displayUUID: "display-disconnected", positionOnDisplay: 1,
                currentDisplayIndex: 2, currentSpaceNumber: 3, colorHex: "112233FF")
        ])

        let spaces = [
            Space(
                displayID: "display-1", spaceID: "101", spaceName: "Old1",
                spaceNumber: 1, spaceLabel: "1", isCurrentSpace: true, isFullScreen: false),
            Space(
                displayID: "display-1", spaceID: "102", spaceName: "Old2",
                spaceNumber: 2, spaceLabel: "2", isCurrentSpace: false, isFullScreen: false)
        ]
        let model = BulkRenameModel(spaces: spaces)
        model.setName("Web", for: "101")
        model.setColorHex("3B82F6FF", for: "101")
        model.setName("Dev", for: "102")

        let savedCount = model.commit(to: nameStore)
        XCTAssertEqual(savedCount, 2)
        XCTAssertFalse(model.hasChanges)

        let stored = nameStore.loadAll()
        XCTAssertEqual(stored["101"]?.spaceName, "Web")
        XCTAssertEqual(stored["101"]?.colorHex, "3B82F6FF")
        XCTAssertEqual(stored["101"]?.displayUUID, "display-1")
        XCTAssertEqual(stored["101"]?.positionOnDisplay, 1)
        XCTAssertEqual(stored["102"]?.spaceName, "Dev")
        XCTAssertEqual(stored["500"]?.spaceName, "External")
        XCTAssertEqual(stored["500"]?.colorHex, "112233FF")
    }

    func testRevertAll_RestoresOriginalNamesAndColors() {
        let model = BulkRenameModel(spaces: makeSpaces(count: 3))
        model.setName("Changed", for: "101")
        model.setColorHex("EF4444FF", for: "102")
        XCTAssertEqual(model.dirtyCount, 2)

        model.revertAll()

        XCTAssertFalse(model.hasChanges)
        XCTAssertEqual(model.rows[0].name, "Web")
        XCTAssertNil(model.rows[1].colorHex)
    }

    func testNavigationNextAndPreviousSpaceID() {
        let model = BulkRenameModel(spaces: makeSpaces(count: 3))
        XCTAssertEqual(model.nextEditableSpaceID(after: "101"), "102")
        XCTAssertEqual(model.nextEditableSpaceID(after: "103"), nil)
        XCTAssertEqual(model.previousEditableSpaceID(before: "102"), "101")
        XCTAssertEqual(model.previousEditableSpaceID(before: "101"), nil)
    }
}
