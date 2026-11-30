//
//  WorkspaceWindowInventoryTests.swift
//  SpacemanTests
//

import XCTest
@testable import Spaceman

final class WorkspaceWindowInventoryTests: XCTestCase {

    private func makeSpace(number: Int, name: String = "", label: String? = nil) -> Space {
        Space(
            displayID: "A", spaceID: "s\(number)", spaceName: name,
            spaceNumber: number, spaceLabel: label ?? "\(number)",
            isCurrentSpace: false, isFullScreen: false)
    }

    private func makeWindow(id: CGWindowID, pid: pid_t, app: String, zIndex: Int) -> WorkspaceWindow {
        WorkspaceWindow(
            windowID: id, ownerPID: pid, appName: app,
            normalizedFrame: CGRect(x: 0.1, y: 0.1, width: 0.5, height: 0.5),
            zIndex: zIndex)
    }

    // MARK: - normalize

    func testNormalize_MapsWindowWithinDisplay() {
        let display = CGRect(x: 1440, y: 0, width: 1000, height: 500)
        let window = CGRect(x: 1690, y: 125, width: 500, height: 250)
        let norm = WorkspaceWindowInventory.normalize(windowFrame: window, in: display)
        XCTAssertEqual(norm.minX, 0.25, accuracy: 0.001)
        XCTAssertEqual(norm.minY, 0.25, accuracy: 0.001)
        XCTAssertEqual(norm.width, 0.5, accuracy: 0.001)
        XCTAssertEqual(norm.height, 0.5, accuracy: 0.001)
    }

    func testNormalize_ClampsPartiallyOffscreenWindow() {
        let display = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let window = CGRect(x: -200, y: 800, width: 400, height: 400)
        let norm = WorkspaceWindowInventory.normalize(windowFrame: window, in: display)
        XCTAssertEqual(norm.minX, 0, accuracy: 0.001)
        XCTAssertEqual(norm.minY, 0.8, accuracy: 0.001)
        XCTAssertEqual(norm.width, 0.2, accuracy: 0.001)
        XCTAssertEqual(norm.height, 0.2, accuracy: 0.001)
    }

    func testNormalize_ZeroDisplayReturnsZero() {
        let norm = WorkspaceWindowInventory.normalize(
            windowFrame: CGRect(x: 10, y: 10, width: 100, height: 100),
            in: .zero)
        XCTAssertEqual(norm, .zero)
    }

    // MARK: - shouldInclude

    func testShouldInclude_SingleSpaceWindowIncluded() {
        XCTAssertTrue(WorkspaceWindowInventory.shouldInclude(spaceIDs: ["s1"], totalDesktopSpaces: 4))
    }

    func testShouldInclude_StickyAllSpacesWindowExcludedWhenMultipleDesktops() {
        XCTAssertFalse(WorkspaceWindowInventory.shouldInclude(
            spaceIDs: ["s1", "s2", "s3"], totalDesktopSpaces: 3))
    }

    func testShouldInclude_SingleDesktopKeepsWindow() {
        XCTAssertTrue(WorkspaceWindowInventory.shouldInclude(spaceIDs: ["s1"], totalDesktopSpaces: 1))
    }

    func testShouldInclude_EmptySpaceIDsExcluded() {
        XCTAssertFalse(WorkspaceWindowInventory.shouldInclude(spaceIDs: [], totalDesktopSpaces: 3))
    }

    // MARK: - distinctApps

    func testDistinctApps_PreservesZOrderAndCounts() {
        let windows = [
            makeWindow(id: 3, pid: 200, app: "Slack", zIndex: 2),
            makeWindow(id: 1, pid: 100, app: "Cursor", zIndex: 0),
            makeWindow(id: 2, pid: 100, app: "Cursor", zIndex: 1)
        ]
        let apps = WorkspaceWindowInventory.distinctApps(for: windows)
        XCTAssertEqual(apps, [
            WorkspaceAppSummary(ownerPID: 100, appName: "Cursor", windowCount: 2),
            WorkspaceAppSummary(ownerPID: 200, appName: "Slack", windowCount: 1)
        ])
    }

    // MARK: - matches

    func testMatches_MatchesSpaceNameNumberAndRunningApps() {
        let space = makeSpace(number: 3, name: "Comms")
        let windows = [makeWindow(id: 1, pid: 42, app: "Slack", zIndex: 0)]

        XCTAssertTrue(WorkspaceWindowInventory.matches(query: "", space: space, windows: windows))
        XCTAssertTrue(WorkspaceWindowInventory.matches(query: "com", space: space, windows: windows))
        XCTAssertTrue(WorkspaceWindowInventory.matches(query: "3", space: space, windows: windows))
        XCTAssertTrue(WorkspaceWindowInventory.matches(query: "sla", space: space, windows: windows))
        XCTAssertFalse(WorkspaceWindowInventory.matches(query: "xcode", space: space, windows: windows))
    }

    func testDisplayTitle_TreatsPlaceholderDashesAsDefaultDesktopName() {
        let unnamed = makeSpace(number: 2, name: "---")
        XCTAssertEqual(WorkspaceWindowInventory.displayTitle(for: unnamed), "Desktop 2")
    }
}
