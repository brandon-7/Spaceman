//
//  WindowMover.swift
//  Spaceman
//
//  Created on 2026-11-28.
//  Co-author: Claude Code
//
//  Moves the focused window to another space, like AeroSpace's
//  `move-node-to-workspace` or Hyprland's `movetoworkspace`.
//
//  macOS has no public API for this, and the private one
//  (CGSMoveWindowsToManagedSpace) no longer works without disabling SIP.
//  So this does what people do by hand: hold the window by its title bar,
//  switch space while holding it, then let go. macOS carries a window
//  that is being held along to the new space.
//

import Cocoa
import os.log

final class WindowMover {
    private let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "windowMover")
    private var spaceChangeObserver: NSObjectProtocol?
    private var timeout: DispatchWorkItem?
    private var isMoving = false

    /// How long to wait for the space switch before giving up.
    private static let switchTimeout: TimeInterval = 2.0
    /// How long to keep holding after the space changed, so the slide animation can finish.
    private static let settleDelay: TimeInterval = 0.25
    /// How long to wait for the user to let go of ⌥⇧ before pressing the mouse anyway.
    private static let modifierReleaseTimeout: TimeInterval = 1.0

    // MARK: - Target selection (pure, testable)

    enum TargetError: Error, Equatable {
        case noSuchSpace
        case alreadyThere
        case fullScreen
        case otherDisplay
    }

    /// The space to move the window to, by its global space number (as shown in the menu bar).
    /// A held window can only travel to a desktop on the display it is on.
    static func resolveTarget(
        number: Int, spaces: [Space], focusedDisplayID: String?
    ) -> Result<Space, TargetError> {
        guard let target = spaces.first(where: { $0.spaceNumber == number }) else {
            return .failure(.noSuchSpace)
        }
        if target.isCurrentSpace { return .failure(.alreadyThere) }
        if target.isFullScreen { return .failure(.fullScreen) }
        if let focusedDisplayID, target.displayID != focusedDisplayID {
            return .failure(.otherDisplay)
        }
        return .success(target)
    }

    // MARK: - Grab point (pure, testable)

    /// Roles that are safe to press and hold: they drag the window instead of doing something.
    /// Not AXStaticText: clicking a document title opens its rename popover in many apps.
    static let draggableRoles: Set<String> = [
        "AXWindow", "AXToolbar", "AXGroup", "AXUnknown"
    ]

    /// Points to probe, left to right along the title bar, starting just right of the
    /// traffic-light buttons. Coordinates are global, top-left origin (as AX and CGEvent use).
    static func grabCandidates(
        windowFrame: CGRect, trafficLightFrames: [CGRect], step: CGFloat = 16
    ) -> [CGPoint] {
        let rightmost = trafficLightFrames.max(by: { $0.maxX < $1.maxX })
        let y = rightmost?.midY ?? (windowFrame.minY + 12)
        let startX = (rightmost?.maxX ?? windowFrame.minX) + 12
        let endX = windowFrame.maxX - 8
        guard startX <= endX else { return [CGPoint(x: windowFrame.midX, y: y)] }
        return stride(from: startX, through: endX, by: step).map { CGPoint(x: $0, y: y) }
    }

    /// Search outward from the center and skip controls and failed hit tests.
    static func grabPoints(_ probes: [(point: CGPoint, role: String?)], centerX: CGFloat) -> [CGPoint] {
        let candidates = probes.filter { $0.role.map(Self.draggableRoles.contains) == true }
            .sorted { abs($0.point.x - centerX) < abs($1.point.x - centerX) }
        // Try separated title-bar regions. A generic accessibility group can contain non-draggable chrome.
        var points = [CGPoint]()
        for candidate in candidates where points.allSatisfy({ abs($0.x - candidate.point.x) >= 64 }) {
            points.append(candidate.point)
            if points.count == 4 { break }
        }
        return points
    }

    // MARK: - Moving

    /// Move the focused window by holding it while `switchToTarget` switches spaces.
    /// - Parameters:
    ///   - switchToTarget: starts the space switch; returns false if it could not be started
    ///   - onFailure: called on the main thread when the window could not be moved
    func moveFocusedWindow(
        targetSpaceID: String, switchToTarget: @escaping () -> Bool, onFailure: @escaping () -> Void
    ) {
        guard !isMoving else { return }
        guard AXIsProcessTrusted() else {
            log.error("move window: no accessibility permission")
            onFailure()
            return
        }
        isMoving = true
        // The hotkey's ⌥⇧ are usually still held; a shift-click would not grab the window.
        waitForModifierRelease(until: Date().addingTimeInterval(Self.modifierReleaseTimeout)) { [weak self] in
            self?.startMove(targetSpaceID: targetSpaceID, switchToTarget: switchToTarget, onFailure: onFailure)
        }
    }

    private func waitForModifierRelease(until deadline: Date, then action: @escaping () -> Void) {
        let held = CGEventSource.flagsState(.combinedSessionState)
            .intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
        if held.isEmpty || Date() >= deadline {
            action()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
            self?.waitForModifierRelease(until: deadline, then: action)
        }
    }

    private func startMove(
        targetSpaceID: String, switchToTarget: @escaping () -> Bool, onFailure: @escaping () -> Void
    ) {
        guard let focused = Self.focusedWindow() else {
            return fail("no focused window", onFailure)
        }
        let app = focused.app
        let window = focused.window
        if Self.bool(window, "AXFullScreen") == true {
            return fail("focused window is full screen", onFailure)
        }
        guard let frame = Self.frame(of: window) else {
            return fail("focused window has no frame", onFailure)
        }
        let buttons = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton"]
            .compactMap { Self.element(window, $0) }
            .compactMap(Self.frame(of:))
        let probes = Self.grabCandidates(windowFrame: frame, trafficLightFrames: buttons)
            .map { (point: $0, role: Self.role(at: $0, in: app, window: window)) }
        var windowID = CGWindowID(0)
        guard _AXUIElementGetWindow(window, &windowID) == .success,
              let destination = UInt64(targetSpaceID),
              let initialSpaces = Self.spaceIDs(of: windowID), initialSpaces.count == 1,
              !initialSpaces.contains(destination) else {
            return fail("could not identify a movable single-desktop window", onFailure)
        }
        let points = Self.grabPoints(probes, centerX: frame.midX)
        let cursor = CGEvent(source: nil)?.location ?? frame.origin
        func tryGrab(_ remaining: ArraySlice<CGPoint>) {
            guard let point = remaining.first, let before = Self.frame(of: window),
                  let current = Self.focusedWindow(), CFEqual(current.window, window) else {
                CGWarpMouseCursorPosition(cursor)
                return fail("could not establish a title-bar drag", onFailure)
            }
            let dx: CGFloat = point.x < frame.midX ? 16 : -16
            let drag = CGPoint(x: point.x + dx, y: point.y + 8)
            post(.mouseMoved, at: point)
            post(.leftMouseDown, at: point)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.post(.leftMouseDragged, at: drag, deltaX: Int64(dx), deltaY: 8)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    guard let after = Self.frame(of: window), before.origin != after.origin else {
                        self.post(.leftMouseUp, at: drag)
                        return tryGrab(remaining.dropFirst())
                    }
                    self.waitForSpaceChange(onChange: {
                        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) {
                            self.release(at: drag, restoring: cursor)
                            if Self.spaceIDs(of: windowID) != [destination] {
                                self.log.error("move window: window did not land on requested desktop")
                                onFailure()
                            }
                        }
                    }, onTimeout: {
                        self.release(at: drag, restoring: cursor)
                        self.fail("space did not change", onFailure)
                    })
                    if !switchToTarget() {
                        self.cancelWait()
                        self.release(at: drag, restoring: cursor)
                        self.fail("could not switch to target space", onFailure)
                    }
                }
            }
        }
        tryGrab(points[...])
    }

    private static func spaceIDs(of windowID: CGWindowID) -> [UInt64]? {
        let windows = [NSNumber(value: windowID)] as CFArray
        // kCGSAllSpacesMask includes on-screen and off-screen desktops.
        let ids = CGSCopySpacesForWindows(_CGSDefaultConnection(), 7, windows)?.takeRetainedValue() as? [NSNumber]
        return ids?.map { $0.uint64Value }
    }

    private func release(at point: CGPoint, restoring cursor: CGPoint) {
        post(.leftMouseUp, at: point)
        CGWarpMouseCursorPosition(cursor)
        isMoving = false
    }

    private func fail(_ reason: String, _ onFailure: () -> Void) {
        log.error("move window: \(reason, privacy: .public)")
        isMoving = false
        onFailure()
    }

    private func post(_ type: CGEventType, at point: CGPoint, deltaX: Int64 = 0, deltaY: Int64 = 0) {
        let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .hidSystemState),
            mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        event?.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event?.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        event?.post(tap: .cghidEventTap)
    }

    private func waitForSpaceChange(onChange: @escaping () -> Void, onTimeout: @escaping () -> Void) {
        let work = DispatchWorkItem { [weak self] in
            self?.cancelWait()
            onTimeout()
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.switchTimeout, execute: work)
        spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.cancelWait()
            onChange()
        }
    }

    private func cancelWait() {
        timeout?.cancel()
        timeout = nil
        if let observer = spaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            spaceChangeObserver = nil
        }
    }

    // MARK: - Accessibility helpers

    private static func focusedWindow() -> (app: AXUIElement, window: AXUIElement)? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(pid)
        guard let window = element(app, kAXFocusedWindowAttribute) else { return nil }
        return (app, window)
    }

    private static func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast
    }

    private static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? Bool
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var position = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable force_cast
        AXValueGetValue(positionRef as! AXValue, .cgPoint, &position)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        // swiftlint:enable force_cast
        return CGRect(origin: position, size: size)
    }

    /// Role of the element at `point`, or nil if hit-testing failed.
    /// Anything that belongs to another window counts as not draggable.
    private static func role(at point: CGPoint, in app: AXUIElement, window: AXUIElement) -> String? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success,
              let hit
        else { return nil }
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(hit, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? "AXUnknown"
        let owner = role == "AXWindow" ? hit : element(hit, kAXWindowAttribute)
        if let owner, !CFEqual(owner, window) { return "AXOtherWindow" }
        return role
    }
}
