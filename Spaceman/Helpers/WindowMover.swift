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

    /// Pick the first probe that hit a draggable part of the window.
    /// `role` is nil when hit-testing failed; if every probe failed, the first point is a
    /// reasonable guess. If probes hit only controls (buttons, fields), there is no safe spot.
    static func chooseGrabPoint(_ probes: [(point: CGPoint, role: String?)]) -> CGPoint? {
        if let hit = probes.first(where: { $0.role.map(draggableRoles.contains) ?? false }) {
            return hit.point
        }
        if !probes.isEmpty && probes.allSatisfy({ $0.role == nil }) {
            return probes[0].point
        }
        return nil
    }

    // MARK: - Moving

    /// Move the focused window by holding it while `switchToTarget` switches spaces.
    /// - Parameters:
    ///   - switchToTarget: starts the space switch; returns false if it could not be started
    ///   - onFailure: called on the main thread when the window could not be moved
    func moveFocusedWindow(switchToTarget: @escaping () -> Bool, onFailure: @escaping () -> Void) {
        guard !isMoving else { return }
        guard AXIsProcessTrusted() else {
            log.error("move window: no accessibility permission")
            onFailure()
            return
        }
        isMoving = true
        // The hotkey's ⌥⇧ are usually still held; a shift-click would not grab the window.
        waitForModifierRelease(until: Date().addingTimeInterval(Self.modifierReleaseTimeout)) { [weak self] in
            self?.startMove(switchToTarget: switchToTarget, onFailure: onFailure)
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

    private func startMove(switchToTarget: @escaping () -> Bool, onFailure: @escaping () -> Void) {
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
        guard let grabPoint = Self.chooseGrabPoint(probes) else {
            return fail("no draggable spot in the title bar", onFailure)
        }

        let cursor = CGEvent(source: nil)?.location ?? grabPoint
        // Move far enough to start a title-bar drag before the Space switch.
        let dragOffset = grabPoint.x < frame.midX ? 8 : -8
        let dragPoint = CGPoint(x: grabPoint.x + CGFloat(dragOffset), y: grabPoint.y)
        post(.mouseMoved, at: grabPoint)
        post(.leftMouseDown, at: grabPoint)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.post(.leftMouseDragged, at: dragPoint, deltaX: Int64(dragOffset))
            self.waitForSpaceChange(
                onChange: {
                    DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) {
                        self.release(at: dragPoint, restoring: cursor)
                    }
                },
                onTimeout: {
                    self.release(at: dragPoint, restoring: cursor)
                    self.log.error("move window: space did not change")
                    onFailure()
                })
            if !switchToTarget() {
                self.cancelWait()
                self.release(at: dragPoint, restoring: cursor)
                self.log.error("move window: could not switch to target space")
                onFailure()
            }
        }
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

    private func post(_ type: CGEventType, at point: CGPoint, deltaX: Int64 = 0) {
        let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .hidSystemState),
            mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        event?.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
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
