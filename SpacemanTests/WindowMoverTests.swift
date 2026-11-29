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

    // MARK: - resolveTarget

    func testResolveTarget_DesktopOnSameDisplay() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2)]
        let result = WindowMover.resolveTarget(number: 2, spaces: spaces, focusedDisplayID: "A")
        XCTAssertEqual(try result.get().spaceID, "s2")
    }

    func testResolveTarget_NoSuchSpace() {
        let spaces = [makeSpace(number: 1, current: true)]
        let result = WindowMover.resolveTarget(number: 5, spaces: spaces, focusedDisplayID: "A")
        XCTAssertEqual(result.failureValue, .noSuchSpace)
    }

    func testResolveTarget_AlreadyThere() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2)]
        let result = WindowMover.resolveTarget(number: 1, spaces: spaces, focusedDisplayID: "A")
        XCTAssertEqual(result.failureValue, .alreadyThere)
    }

    func testResolveTarget_FullScreenSpaceRejected() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2, fullScreen: true)]
        let result = WindowMover.resolveTarget(number: 2, spaces: spaces, focusedDisplayID: "A")
        XCTAssertEqual(result.failureValue, .fullScreen)
    }

    func testResolveTarget_OtherDisplayRejected() {
        let spaces = [
            makeSpace(number: 1, display: "A", current: true),
            makeSpace(number: 2, display: "B", current: true),
            makeSpace(number: 3, display: "B"),
        ]
        let result = WindowMover.resolveTarget(number: 3, spaces: spaces, focusedDisplayID: "A")
        XCTAssertEqual(result.failureValue, .otherDisplay)
    }

    func testResolveTarget_UnknownFocusedDisplayAllowsAny() {
        let spaces = [makeSpace(number: 1, current: true), makeSpace(number: 2, display: "B")]
        let result = WindowMover.resolveTarget(number: 2, spaces: spaces, focusedDisplayID: nil)
        XCTAssertEqual(try result.get().spaceID, "s2")
    }

    // MARK: - grabCandidates

    func testGrabCandidates_StartRightOfTrafficLights() {
        let window = CGRect(x: 100, y: 50, width: 400, height: 300)
        let buttons = [
            CGRect(x: 108, y: 56, width: 14, height: 14),
            CGRect(x: 128, y: 56, width: 14, height: 14),
            CGRect(x: 148, y: 56, width: 14, height: 14),
        ]
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: buttons)
        XCTAssertEqual(points.first, CGPoint(x: 174, y: 63))
        XCTAssertTrue(points.allSatisfy { $0.y == 63 && $0.x <= window.maxX - 8 })
        XCTAssertEqual(points[1].x - points[0].x, 16)
    }

    func testGrabCandidates_NoButtonsUsesTopOfWindow() {
        let window = CGRect(x: 0, y: 25, width: 200, height: 100)
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: [])
        XCTAssertEqual(points.first, CGPoint(x: 12, y: 37))
    }

    func testGrabCandidates_TinyWindowFallsBackToMiddle() {
        let window = CGRect(x: 0, y: 0, width: 20, height: 20)
        let buttons = [CGRect(x: 2, y: 2, width: 14, height: 14)]
        let points = WindowMover.grabCandidates(windowFrame: window, trafficLightFrames: buttons)
        XCTAssertEqual(points, [CGPoint(x: 10, y: 9)])
    }

    // MARK: - chooseGrabPoint

    func testChooseGrabPoint_SkipsControls() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXButton"),
            (CGPoint(x: 2, y: 0), "AXTextField"),
            (CGPoint(x: 3, y: 0), "AXToolbar"),
        ]
        XCTAssertEqual(WindowMover.grabPoints(probes, centerX: 2).first, CGPoint(x: 3, y: 0))
    }

    func testChooseGrabPoint_SkipsOtherWindows() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXOtherWindow"),
            (CGPoint(x: 2, y: 0), "AXWindow"),
        ]
        XCTAssertEqual(WindowMover.grabPoints(probes, centerX: 2).first, CGPoint(x: 2, y: 0))
    }

    func testChooseGrabPoint_AllHitTestsFailedSkipsDrag() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), nil),
            (CGPoint(x: 2, y: 0), nil),
        ]
        XCTAssertNil(WindowMover.grabPoints(probes, centerX: 2).first)
    }

    func testChooseGrabPoint_OnlyControlsMeansNoSafeSpot() {
        let probes: [(point: CGPoint, role: String?)] = [
            (CGPoint(x: 1, y: 0), "AXButton"),
            (CGPoint(x: 2, y: 0), nil),
        ]
        XCTAssertNil(WindowMover.grabPoints(probes, centerX: 2).first)
    }

    func testChooseGrabPoint_Empty() {
        XCTAssertNil(WindowMover.grabPoints([], centerX: 0).first)
    }
}

private extension Result {
    var failureValue: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}
