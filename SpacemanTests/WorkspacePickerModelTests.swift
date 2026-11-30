//
//  WorkspacePickerModelTests.swift
//  SpacemanTests
//

import XCTest
@testable import Spaceman

final class WorkspacePickerModelTests: XCTestCase {

    private func makeSpaces(count: Int, current: Int = 1) -> [Space] {
        (1...count).map { num in
            Space(
                displayID: "A", spaceID: "s\(num)",
                spaceName: num == 2 ? "Code" : (num == 3 ? "Chat" : ""),
                spaceNumber: num, spaceLabel: "\(num)",
                isCurrentSpace: num == current, isFullScreen: false)
        }
    }

    // MARK: - Initial selection

    func testInit_BrowseSelectsCurrentSpace() {
        let spaces = makeSpaces(count: 5, current: 3)
        let model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s3", canMoveWindow: true, initialMode: .browse, columns: 3)
        XCTAssertEqual(model.selectedIndex, 2)
    }

    func testInit_MoveModeSkipsSourceSpace() {
        let spaces = makeSpaces(count: 5, current: 1)
        let model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s1", canMoveWindow: true, initialMode: .moveWindow, columns: 3)
        XCTAssertEqual(model.selectedIndex, 1)
    }

    // MARK: - 2D Grid navigation

    func testMoveSelection_2DGridWithPartialLastRow() {
        // 5 items in 3 columns:
        // [0] [1] [2]
        // [3] [4]
        let spaces = makeSpaces(count: 5, current: 1)
        var model = WorkspacePickerModel(spaces: spaces, initialMode: .browse, columns: 3)
        XCTAssertEqual(model.selectedIndex, 0)

        model.moveSelection(.right)
        XCTAssertEqual(model.selectedIndex, 1)

        model.moveSelection(.right)
        XCTAssertEqual(model.selectedIndex, 2)

        // Down from col 2 clamps to last item (4) on partial bottom row
        model.moveSelection(.down)
        XCTAssertEqual(model.selectedIndex, 4)

        // Up from 4 moves to 4 - 3 = 1
        model.moveSelection(.up)
        XCTAssertEqual(model.selectedIndex, 1)

        // Tab wraps around from end to start
        model.selectIndex(4)
        model.moveSelection(.next)
        XCTAssertEqual(model.selectedIndex, 0)

        model.moveSelection(.previous)
        XCTAssertEqual(model.selectedIndex, 4)
    }

    // MARK: - Search filtering by space & app

    func testSetQuery_FiltersByAppNameAndSpaceName() {
        let spaces = makeSpaces(count: 4, current: 1)
        let windowsBySpace: [String: [WorkspaceWindow]] = [
            "s4": [
                WorkspaceWindow(
                    windowID: 10, ownerPID: 99, appName: "Ghostty",
                    normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), zIndex: 0)
            ]
        ]
        var model = WorkspacePickerModel(
            spaces: spaces, windowsBySpaceID: windowsBySpace, initialMode: .browse, columns: 2)

        model.setQuery("ghost")
        XCTAssertEqual(model.matches.map(\.spaceID), ["s4"])

        model.setQuery("code")
        XCTAssertEqual(model.matches.map(\.spaceID), ["s2"])

        model.setQuery("")
        XCTAssertEqual(model.matches.count, 4)
    }

    // MARK: - Action resolution & mode toggling

    func testResolveAction_BrowseModeSwitchAndShiftMove() {
        let spaces = makeSpaces(count: 4, current: 1)
        let model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s1", canMoveWindow: true, initialMode: .browse, columns: 2)

        XCTAssertEqual(model.resolveAction(at: 2, shift: false, option: false), .switchTo(spaces[2]))
        XCTAssertEqual(
            model.resolveAction(at: 2, shift: true, option: false),
            .moveWindow(to: spaces[2], behavior: .stayOnCurrent))
        XCTAssertEqual(
            model.resolveAction(at: 2, shift: true, option: true),
            .moveWindow(to: spaces[2], behavior: .follow))
        // Cannot shift-move onto the source space
        XCTAssertNil(model.resolveAction(at: 0, shift: true, option: false))
    }

    func testResolveAction_MoveModeDefaultStayAndModifierFollow() {
        let spaces = makeSpaces(count: 4, current: 1)
        let model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s1", canMoveWindow: true, initialMode: .moveWindow, columns: 2)

        XCTAssertEqual(
            model.resolveAction(at: 1, shift: false, option: false),
            .moveWindow(to: spaces[1], behavior: .stayOnCurrent))
        XCTAssertEqual(
            model.resolveAction(at: 1, shift: true, option: false),
            .moveWindow(to: spaces[1], behavior: .follow))
        XCTAssertEqual(
            model.resolveAction(at: 1, shift: false, option: true),
            .moveWindow(to: spaces[1], behavior: .follow))
        XCTAssertNil(model.resolveAction(at: 0, shift: false, option: false))
    }

    func testToggleMode_SkipsSourceSpaceWhenEnteringMoveMode() {
        let spaces = makeSpaces(count: 3, current: 1)
        var model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s1", canMoveWindow: true, initialMode: .browse, columns: 3)
        XCTAssertEqual(model.selectedIndex, 0)

        model.toggleMode()
        XCTAssertEqual(model.mode, .moveWindow)
        XCTAssertEqual(model.selectedIndex, 1)
    }

    // MARK: - Digit quick-pick

    func testResolveDigitPick_WorksOnlyWhenQueryIsEmpty() {
        let spaces = makeSpaces(count: 4, current: 1)
        var model = WorkspacePickerModel(
            spaces: spaces, sourceSpaceID: "s1", canMoveWindow: true, initialMode: .moveWindow, columns: 2)

        XCTAssertEqual(
            model.resolveDigitPick(3, shift: false, option: false),
            .moveWindow(to: spaces[2], behavior: .stayOnCurrent))
        XCTAssertEqual(
            model.resolveDigitPick(3, shift: true, option: false),
            .moveWindow(to: spaces[2], behavior: .follow))

        model.setQuery("c")
        XCTAssertNil(model.resolveDigitPick(2, shift: false, option: false))
    }
}
