//
//  WindowMoverTests.swift
//  SpacemanTests
//
//  Created on 2026-11-28.
//  Co-author: Claude Code
//

import XCTest
@testable import Spaceman

final class WindowMoverTests: XCTestCase {

    private func makeSpace(
        number: Int, display: String = "A", current: Bool = false, fullScreen: Bool = false
    ) -> Space {
        Space(displayID: display, spaceID: "s\(number)", spaceName: "", spaceNumber: number,
              spaceLabel: "\(number)", isCurrentSpace: current, isFullScreen: fullScreen)
    }

    // MARK: - resolvePlan

    func testResolvePlan_DesktopOnSameDisplay() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2)]
        let result = WindowMover.resolvePlan(number: 2, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(try? result.get(), .sameDisplay(target: spaces[1]))
    }

    func testResolvePlan_NoSuchSpace() {
        let spaces = [makeSpace(number: 1, current: true)]
        let result = WindowMover.resolvePlan(number: 5, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(result.failureValue, .noSuchSpace)
    }

    func testResolvePlan_AlreadyThereByCurrentFlag() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2)]
        let result = WindowMover.resolvePlan(number: 1, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(result.failureValue, .alreadyThere)
    }

    func testResolvePlan_AlreadyThereBySourceSpaceID() {
        let spaces = [makeSpace(number: 1, current: false), makeSpace(number: 2, current: true)]
        let result = WindowMover.resolvePlan(
            number: 1, spaces: spaces, sourceDisplayID: "A", sourceSpaceID: "s1")
        XCTAssertEqual(result.failureValue, .alreadyThere)
    }

    func testResolvePlan_FullScreenSpaceRejected() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2, fullScreen: true)]
        let result = WindowMover.resolvePlan(number: 2, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(result.failureValue, .fullScreen)
    }

    func testResolvePlan_OtherDisplayActiveSpace() {
        let spaces = [
            makeSpace(number: 1, display: "A", current: true),
            makeSpace(number: 2, display: "B", current: true),
            makeSpace(number: 3, display: "B")
        ]
        let result = WindowMover.resolvePlan(number: 2, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(try? result.get(), .otherDisplayActive(target: spaces[1]))
    }

    func testResolvePlan_OtherDisplayInactiveSpace() {
        let spaces = [
            makeSpace(number: 1, display: "A", current: true),
            makeSpace(number: 2, display: "B", current: true),
            makeSpace(number: 3, display: "B")
        ]
        let result = WindowMover.resolvePlan(number: 3, spaces: spaces, sourceDisplayID: "A")
        XCTAssertEqual(try? result.get(), .otherDisplayInactive(target: spaces[2]))
    }

    func testResolvePlan_UnknownSourceDisplayDefaultsToSameDisplay() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2, display: "B")]
        let result = WindowMover.resolvePlan(number: 2, spaces: spaces, sourceDisplayID: nil)
        XCTAssertEqual(try? result.get(), .sameDisplay(target: spaces[1]))
    }

    // MARK: - Cross-display geometry

    func testRepositionedOrigin_PreservesRelativePlacement() {
        let source = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let target = CGRect(x: 1000, y: 25, width: 2000, height: 1000)
        // Centered window on source
        let window = CGRect(x: 300, y: 200, width: 400, height: 400)
        let origin = WindowMover.repositionedOrigin(windowFrame: window, from: source, to: target)
        XCTAssertEqual(origin.x, 1800, accuracy: 0.5)
        XCTAssertEqual(origin.y, 325, accuracy: 0.5)
    }

    func testRepositionedOrigin_ClampsOversizedWindowInsideTarget() {
        let source = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let target = CGRect(x: 2560, y: 30, width: 1280, height: 770)
        let oversized = CGRect(x: 100, y: 100, width: 1800, height: 1100)
        let origin = WindowMover.repositionedOrigin(windowFrame: oversized, from: source, to: target)
        XCTAssertEqual(origin, CGPoint(x: 2560, y: 30))
    }

    func testAxRectFromVisibleFrame_ConvertsBottomLeftToTopLeft() {
        // Primary screen 1440x900; menu bar 25px at top, dock 50px at bottom
        let visible = CGRect(x: 0, y: 50, width: 1440, height: 825)
        let axRect = WindowMover.axRect(fromVisibleFrame: visible, primaryScreenHeight: 900)
        XCTAssertEqual(axRect, CGRect(x: 0, y: 25, width: 1440, height: 825))
    }

    // MARK: - grabCandidates

    func testGrabCandidates_StartRightOfTrafficLights() {
        let window = CGRect(x: 100, y: 50, width: 400, height: 300)
        let buttons = [
            CGRect(x: 108, y: 56, width: 14, height: 14),
            CGRect(x: 128, y: 56, width: 14, height: 14),
            CGRect(x: 148, y: 56, width: 14, height: 14)
        ]
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: buttons)
        XCTAssertEqual(points.first, CGPoint(x: 174, y: 63))
        XCTAssertTrue(points.allSatisfy { $0.y == 63 && $0.x <= window.maxX - 8 })
        XCTAssertEqual(points[1].x - points[0].x, 16)
    }

    func testGrabCandidates_NoButtonsUsesTopOfWindow() {
        let window = CGRect(x: 0, y: 25, width: 200, height: 100)
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: [])
        XCTAssertEqual(points.first, CGPoint(x: 12, y: 39))
    }

    func testGrabCandidates_TinyWindowFallsBackToMiddle() {
        let window = CGRect(x: 0, y: 0, width: 20, height: 20)
        let buttons = [CGRect(x: 2, y: 2, width: 14, height: 14)]
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: buttons)
        XCTAssertEqual(points, [CGPoint(x: 10, y: 9)])
    }

    func testFallbackGrabCandidates_UsesHighTitleStrip() {
        let window = CGRect(x: 100, y: 50, width: 400, height: 300)
        let points = WindowMover.fallbackGrabCandidates(windowFrame: window)
        XCTAssertEqual(points.first, CGPoint(x: 176, y: 56))
        XCTAssertTrue(points.allSatisfy { $0.y == 56 && $0.x <= window.maxX - 16 })
    }

    // MARK: - grabPoints

    func testChooseGrabPoint_SkipsControls() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXButton"),
            (CGPoint(x: 2, y: 0), "AXTextField"),
            (CGPoint(x: 3, y: 0), "AXToolbar")
        ]
        XCTAssertEqual(WindowMover.grabPoints(probes, centerX: 2).first, CGPoint(x: 3, y: 0))
    }

    func testChooseGrabPoint_SkipsOtherWindows() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXOtherWindow"),
            (CGPoint(x: 2, y: 0), "AXWindow")
        ]
        XCTAssertEqual(WindowMover.grabPoints(probes, centerX: 2).first, CGPoint(x: 2, y: 0))
    }

    func testChooseGrabPoint_AllHitTestsFailedSkipsDrag() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), nil),
            (CGPoint(x: 2, y: 0), nil)
        ]
        XCTAssertNil(WindowMover.grabPoints(probes, centerX: 2).first)
    }

    func testChooseGrabPoint_OnlyControlsMeansNoSafeSpot() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXButton"),
            (CGPoint(x: 2, y: 0), nil)
        ]
        XCTAssertNil(WindowMover.grabPoints(probes, centerX: 2).first)
    }

    func testChooseGrabPoint_Empty() {
        XCTAssertNil(WindowMover.grabPoints([], centerX: 0).first)
    }

    // MARK: - MissionControlWindowMover

    func testMCMover_MatchWindowThumbnailByBundleAndTitle() {
        let candidates = [
            MissionControlWindowMover.ThumbnailCandidate(
                role: "AXButton", identifier: "com.apple.Safari.space.1",
                title: "Docs", description: "", frame: CGRect(x: 100, y: 200, width: 300, height: 200)),
            MissionControlWindowMover.ThumbnailCandidate(
                role: "AXButton", identifier: "com.google.antigravity.space.1",
                title: "Spaceman", description: "", frame: CGRect(x: 500, y: 200, width: 400, height: 300)),
            MissionControlWindowMover.ThumbnailCandidate(
                role: "AXButton", identifier: "com.google.antigravity.space.1",
                title: "Other", description: "", frame: CGRect(x: 900, y: 200, width: 400, height: 300))
        ]
        let idx = MissionControlWindowMover.matchWindowThumbnailIndex(
            bundleID: "com.google.antigravity",
            appName: "Antigravity",
            windowTitle: "Spaceman",
            sourceSpaceID: "1",
            candidates: candidates)
        XCTAssertEqual(idx, 1)
    }

    func testMCMover_MatchSpaceButtonByIndexAndDesktopTitle() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2), makeSpace(number: 3)]
        let buttons = [
            MissionControlWindowMover.SpaceButtonInfo(
                title: "Desktop 1", description: "", frame: CGRect(x: 100, y: 50, width: 120, height: 70)),
            MissionControlWindowMover.SpaceButtonInfo(
                title: "Desktop 2", description: "", frame: CGRect(x: 240, y: 50, width: 120, height: 70)),
            MissionControlWindowMover.SpaceButtonInfo(
                title: "Desktop 3", description: "", frame: CGRect(x: 380, y: 50, width: 120, height: 70))
        ]
        XCTAssertEqual(
            MissionControlWindowMover.matchSpaceButtonIndex(
                target: spaces[1], spacesOnDisplay: spaces, buttons: buttons),
            1)
    }

    func testMCMover_DropPointDiffersForWindowManagerVsDock() {
        let rect = CGRect(x: 240, y: 50, width: 120, height: 70)
        XCTAssertEqual(
            MissionControlWindowMover.spaceDropPoint(for: rect, isWindowManager: true),
            CGPoint(x: 240, y: 50))
        XCTAssertEqual(
            MissionControlWindowMover.spaceDropPoint(for: rect, isWindowManager: false),
            CGPoint(x: 300, y: 85))
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
