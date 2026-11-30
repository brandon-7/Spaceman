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
//  macOS has no public API for moving a window between Spaces on the same
//  display, and the private one (CGSMoveWindowsToManagedSpace) no longer works
//  without disabling SIP. Same-display moves hold the window by its title bar,
//  switch spaces via Mission Control shortcut, restore its origin, and bounce
//  back instantly when staying on the current workspace. Cross-display moves
//  reposition the window directly onto the target display via Accessibility.
//

import Cocoa
import os.log

final class WindowMover {
    private let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "windowMover")
    private let missionControlMover = MissionControlWindowMover()
    private var spaceChangeObserver: NSObjectProtocol?
    private var timeout: DispatchWorkItem?
    private var isMoving = false

    /// How long to wait for the space switch before giving up.
    private static let switchTimeout: TimeInterval = 2.0
    /// How long to keep holding after the space changed, so the slide animation can finish.
    private static let settleDelay: TimeInterval = 0.25
    /// How long to wait for the user to let go of modifiers before pressing the mouse anyway.
    private static let modifierReleaseTimeout: TimeInterval = 1.0

    // MARK: - Types

    enum MoveBehavior: Equatable {
        case stayOnCurrent
        case follow
    }

    enum MovePlan: Equatable {
        case sameDisplay(target: Space)
        case otherDisplayActive(target: Space)
        case otherDisplayInactive(target: Space)

        var target: Space {
            switch self {
            case .sameDisplay(let space),
                 .otherDisplayActive(let space),
                 .otherDisplayInactive(let space):
                return space
            }
        }
    }

    enum TargetError: Error, Equatable {
        case noSuchSpace
        case alreadyThere
        case fullScreen
    }

    enum MoveFailure: Error, Equatable {
        case accessibilityDenied
        case noFocusedWindow
        case fullScreenWindow
        case unmovableWindow
        case missingShortcut
        case dragFailed
        case repositionFailed
        case timeout
        case verificationFailed
    }

    enum CaptureResult {
        case captured(MovableWindow)
        case accessibilityMissing
        case fullScreen(appName: String)
        case noWindow

        var window: MovableWindow? {
            if case .captured(let movable) = self { return movable }
            return nil
        }
    }

    struct MovableWindow {
        let app: AXUIElement
        let window: AXUIElement
        let windowID: CGWindowID
        let appName: String
        let bundleIdentifier: String?
        let windowTitle: String?
        let appIcon: NSImage?
        let frame: CGRect
        let sourceSpaceID: String
        let sourceDisplayID: String?

        var displayLabel: String {
            if let title = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                return "\(appName) — \(title)"
            }
            return appName
        }
    }

    struct MoveCallbacks {
        let switchToTarget: () -> Bool
        let returnToSource: () -> Void
        let onSuccess: (String, String) -> Void
        let onFailure: (MoveFailure) -> Void
    }

    // MARK: - Target resolution (pure, testable)

    /// Resolve a target space by global space number and produce a move plan.
    static func resolvePlan(
        number: Int,
        spaces: [Space],
        sourceDisplayID: String?,
        sourceSpaceID: String? = nil
    ) -> Result<MovePlan, TargetError> {
        guard let target = spaces.first(where: { $0.spaceNumber == number }) else {
            return .failure(.noSuchSpace)
        }
        return resolvePlan(
            target: target,
            sourceDisplayID: sourceDisplayID,
            sourceSpaceID: sourceSpaceID)
    }

    /// Resolve a move plan for an explicit target space.
    static func resolvePlan(
        target: Space,
        sourceDisplayID: String?,
        sourceSpaceID: String? = nil
    ) -> Result<MovePlan, TargetError> {
        if target.isFullScreen { return .failure(.fullScreen) }
        if let sourceSpaceID, target.spaceID == sourceSpaceID {
            return .failure(.alreadyThere)
        }
        if let sourceDisplayID, target.displayID != sourceDisplayID {
            return target.isCurrentSpace
                ? .success(.otherDisplayActive(target: target))
                : .success(.otherDisplayInactive(target: target))
        }
        if target.isCurrentSpace { return .failure(.alreadyThere) }
        return .success(.sameDisplay(target: target))
    }

    /// Compute a clean destination origin (AX top-left coordinates) when moving a window
    /// from `sourceBounds` to `targetVisibleBounds`, preserving proportional placement
    /// while clamping inside the target display.
    static func repositionedOrigin(
        windowFrame: CGRect,
        from sourceBounds: CGRect,
        to targetVisibleBounds: CGRect
    ) -> CGPoint {
        let clampedW = min(windowFrame.width, targetVisibleBounds.width)
        let clampedH = min(windowFrame.height, targetVisibleBounds.height)
        let maxX = max(targetVisibleBounds.minX, targetVisibleBounds.maxX - clampedW)
        let maxY = max(targetVisibleBounds.minY, targetVisibleBounds.maxY - clampedH)

        let relX: CGFloat
        let relY: CGFloat
        if sourceBounds.width > 0 && sourceBounds.height > 0 {
            relX = (windowFrame.midX - sourceBounds.minX) / sourceBounds.width
            relY = (windowFrame.midY - sourceBounds.minY) / sourceBounds.height
        } else {
            relX = 0.5
            relY = 0.5
        }

        let desiredX = targetVisibleBounds.minX + relX * targetVisibleBounds.width - clampedW / 2
        let desiredY = targetVisibleBounds.minY + relY * targetVisibleBounds.height - clampedH / 2
        return CGPoint(
            x: min(max(desiredX, targetVisibleBounds.minX), maxX),
            y: min(max(desiredY, targetVisibleBounds.minY), maxY))
    }

    /// Convert an AppKit bottom-left visibleFrame into AX global top-left coordinates.
    static func axRect(fromVisibleFrame visibleFrame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: visibleFrame.minX,
            y: primaryScreenHeight - visibleFrame.maxY,
            width: visibleFrame.width,
            height: visibleFrame.height)
    }

    // MARK: - Grab point (pure, testable)

    /// Roles that are safe to press and hold: they drag the window instead of doing something.
    /// Not AXStaticText: clicking a document title opens its rename popover in many apps.
    /// AXWebArea is included for Electron/Chromium custom `-webkit-app-region: drag` strips
    /// (interactive web controls return AXButton/AXLink/AXTextField/AXTab instead).
    static let draggableRoles: Set<String> = [
        "AXWindow", "AXToolbar", "AXGroup", "AXUnknown", "AXWebArea"
    ]

    /// Points to probe along the title bar, starting just right of the traffic-light buttons.
    /// Coordinates are global, top-left origin (as AX and CGEvent use).
    static func grabCandidates(
        windowFrame: CGRect, trafficLightFrames: [CGRect], step: CGFloat = 16
    ) -> [CGPoint] {
        let rightmost = trafficLightFrames.max(by: { $0.maxX < $1.maxX })
        let y = rightmost?.midY ?? (windowFrame.minY + 14)
        let startX = (rightmost?.maxX ?? windowFrame.minX) + 12
        let endX = windowFrame.maxX - 8
        guard startX <= endX else { return [CGPoint(x: windowFrame.midX, y: y)] }
        return stride(from: startX, through: endX, by: step).map { CGPoint(x: $0, y: y) }
    }

    /// Fallback probes along the very top edge (`minY + 6`) for tab-heavy / custom-chrome apps
    /// (Chrome, Arc, Electron, Ghostty) where tabs occupy the middle title-bar strip.
    static func fallbackGrabCandidates(windowFrame: CGRect, step: CGFloat = 24) -> [CGPoint] {
        let y = windowFrame.minY + 6
        let startX = windowFrame.minX + 76
        let endX = windowFrame.maxX - 16
        guard startX <= endX else { return [] }
        return stride(from: startX, through: endX, by: step).map { CGPoint(x: $0, y: y) }
    }

    /// Pick well-separated draggable title-bar regions across the full width so apps with
    /// centered URL bars or Command Centers (Safari, Chrome, Electron) are still grabbed.
    static func grabPoints(
        _ probes: [(point: CGPoint, role: String?)], centerX: CGFloat
    ) -> [CGPoint] {
        let valid = probes.filter { $0.role.map(Self.draggableRoles.contains) == true }
        guard !valid.isEmpty else { return [] }

        let minX = valid.map(\.point.x).min() ?? centerX
        let maxX = valid.map(\.point.x).max() ?? centerX
        let span = max(1, maxX - minX)
        // Prefer right of traffic lights (works on most native & Electron apps),
        // then left/right drag gaps away from centered URL/search bars, then center/edges.
        let targets: [CGFloat] = [
            minX + 4,
            minX + span * 0.22,
            minX + span * 0.78,
            centerX,
            maxX - 4
        ]

        var points: [CGPoint] = []
        for targetX in targets {
            let sorted = valid.sorted { abs($0.point.x - targetX) < abs($1.point.x - targetX) }
            if let best = sorted.first(where: { cand in
                points.allSatisfy { abs($0.x - cand.point.x) >= 48 }
            }) {
                points.append(best.point)
                if points.count == 6 { break }
            }
        }
        return points
    }

    // MARK: - Window capture

    private static let captureLog = Logger(
        subsystem: Constants.AppInfo.bundleId, category: "windowMover")

    /// Snapshot the currently focused normal window before opening an overlay or running a move.
    static func captureFocusedWindow(spaces: [Space]) -> MovableWindow? {
        captureFocusedWindowResult(spaces: spaces).window
    }

    /// Snapshot the focused window along with the exact reason if none can be captured.
    static func captureFocusedWindowResult(spaces: [Space]) -> CaptureResult {
        guard AXIsProcessTrusted() else {
            captureLog.error("captureFocusedWindow: AXIsProcessTrusted() is false")
            return .accessibilityMissing
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let candidateApp: NSRunningApplication?
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != ownPID {
            candidateApp = front
        } else {
            candidateApp = topVisibleApplication(excludingPID: ownPID)
        }
        guard let targetApp = candidateApp else {
            captureLog.error("captureFocusedWindow: no candidate application found")
            return .noWindow
        }

        let appName = targetApp.localizedName ?? String(localized: "Window")
        let appElement = AXUIElementCreateApplication(targetApp.processIdentifier)
        guard let window = bestWindow(in: appElement) else {
            captureLog.error("captureFocusedWindow: no AX window for \(appName, privacy: .public)")
            return .noWindow
        }
        if bool(window, "AXFullScreen") == true {
            captureLog.notice("captureFocusedWindow: \(appName, privacy: .public) window is fullscreen")
            return .fullScreen(appName: appName)
        }
        guard let frame = frame(of: window) else {
            captureLog.error("captureFocusedWindow: could not read frame for \(appName, privacy: .public)")
            return .noWindow
        }

        var windowID = CGWindowID(0)
        guard _AXUIElementGetWindow(window, &windowID) == .success, windowID != 0 else {
            captureLog.error("captureFocusedWindow: _AXUIElementGetWindow failed for \(appName, privacy: .public)")
            return .noWindow
        }

        let knownSpaceIDs = Set(spaces.filter { !$0.isFullScreen }.map(\.spaceID))
        let rawSpaceIDs = (spaceIDs(of: windowID) ?? []).map(String.init)
        let matchingSpaces = knownSpaceIDs.isEmpty
            ? rawSpaceIDs
            : rawSpaceIDs.filter { knownSpaceIDs.contains($0) }
        guard matchingSpaces.count == 1 else {
            captureLog.error(
                "captureFocusedWindow: \(appName, privacy: .public) matched \(matchingSpaces.count) spaces")
            return .noWindow
        }

        let sourceSpaceID = matchingSpaces[0]
        let sourceDisplayID = spaces.first(where: { $0.spaceID == sourceSpaceID })?.displayID
        let title = string(window, kAXTitleAttribute)

        return .captured(MovableWindow(
            app: appElement,
            window: window,
            windowID: windowID,
            appName: appName,
            bundleIdentifier: targetApp.bundleIdentifier,
            windowTitle: title,
            appIcon: targetApp.icon,
            frame: frame,
            sourceSpaceID: sourceSpaceID,
            sourceDisplayID: sourceDisplayID))
    }

    private static func bestWindow(in app: AXUIElement) -> AXUIElement? {
        if let focused = element(app, kAXFocusedWindowAttribute) { return focused }
        if let main = element(app, kAXMainWindowAttribute) { return main }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement]
        else { return nil }
        return windows.first { win in
            string(win, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String)
        } ?? windows.first
    }

    private static func topVisibleApplication(excludingPID: pid_t) -> NSRunningApplication? {
        let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
        for entry in list {
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber
            else { continue }
            let pid = pid_t(pidNum.int32Value)
            if pid != excludingPID, let app = NSRunningApplication(processIdentifier: pid) {
                return app
            }
        }
        return nil
    }

    // MARK: - Moving

    /// Move a captured (or currently focused) window according to `plan` and `behavior`.
    func moveWindow(
        _ captured: MovableWindow?,
        plan: MovePlan,
        behavior: MoveBehavior = .stayOnCurrent,
        spaces: [Space],
        callbacks: MoveCallbacks
    ) {
        guard !isMoving else { return }
        guard AXIsProcessTrusted() else {
            log.error("move window: no accessibility permission")
            callbacks.onFailure(.accessibilityDenied)
            return
        }
        isMoving = true
        // Modifiers from the triggering hotkey are often still held; wait briefly before acting.
        waitForModifierRelease(until: Date().addingTimeInterval(Self.modifierReleaseTimeout)) { [weak self] in
            self?.executeMove(captured, plan: plan, behavior: behavior, spaces: spaces, callbacks: callbacks)
        }
    }

    private func executeMove(
        _ captured: MovableWindow?,
        plan: MovePlan,
        behavior: MoveBehavior,
        spaces: [Space],
        callbacks: MoveCallbacks
    ) {
        guard let targetWindow = captured ?? Self.captureFocusedWindow(spaces: spaces) else {
            return fail("no movable focused window", .noFocusedWindow, callbacks.onFailure)
        }
        guard let destination = UInt64(plan.target.spaceID) else {
            return fail("invalid target space ID", .unmovableWindow, callbacks.onFailure)
        }
        if let currentSpaces = Self.spaceIDs(of: targetWindow.windowID), currentSpaces.contains(destination) {
            isMoving = false
            callbacks.onSuccess(targetWindow.sourceSpaceID, plan.target.spaceID)
            return
        }

        switch plan {
        case .sameDisplay(let target):
            moveViaMissionControlPrimary(
                targetWindow, target: target, destination: destination,
                spaces: spaces, behavior: behavior, callbacks: callbacks)
        case .otherDisplayActive(let target):
            moveToActiveOtherDisplay(
                targetWindow, target: target, destination: destination,
                behavior: behavior, callbacks: callbacks)
        case .otherDisplayInactive(let target):
            moveToInactiveOtherDisplay(
                targetWindow, target: target, destination: destination,
                behavior: behavior, callbacks: callbacks)
        }
    }

    // MARK: - Same-display move

    private static var nextEventNumber: Int64 = 100

    /// Primary path for all windows (native AppKit, Electron, Chromium):
    /// drive Mission Control via WindowManager's Accessibility tree, falling
    /// back to direct title-bar dragging only if Mission Control does not land.
    private func moveViaMissionControlPrimary(
        _ movable: MovableWindow,
        target: Space,
        destination: UInt64,
        spaces: [Space],
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        missionControlMover.move(movable, to: target, spaces: spaces, behavior: behavior) { [weak self] landed in
            guard let self else { return }
            if landed {
                self.isMoving = false
                callbacks.onSuccess(movable.sourceSpaceID, target.spaceID)
                return
            }
            self.log.notice("mc move did not land; falling back to direct title-bar drag")
            self.moveOnSameDisplay(
                movable, target: target, destination: destination,
                behavior: behavior, callbacks: callbacks)
        }
    }

    private func moveOnSameDisplay(
        _ movable: MovableWindow,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        Self.focusWindow(movable)
        // Allow any closing overlay (e.g. WorkspacePicker) to disappear and target window to focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            self.beginTitleBarProbing(
                movable, target: target, destination: destination,
                behavior: behavior, callbacks: callbacks)
        }
    }

    private func beginTitleBarProbing(
        _ movable: MovableWindow,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        guard let frame = Self.frame(of: movable.window) else {
            return fail("window has no frame", .noFocusedWindow, callbacks.onFailure)
        }
        let buttons = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton"]
            .compactMap { Self.element(movable.window, $0) }
            .compactMap(Self.frame(of:))
        let primaryProbes = Self.grabCandidates(windowFrame: frame, trafficLightFrames: buttons)
            .map { (point: $0, role: Self.role(at: $0, in: movable.app, window: movable.window)) }
        let fallbackProbes = Self.fallbackGrabCandidates(windowFrame: frame)
            .map { (point: $0, role: Self.role(at: $0, in: movable.app, window: movable.window)) }
        let points = Self.grabPoints(primaryProbes, centerX: frame.midX)
            + Self.grabPoints(fallbackProbes, centerX: frame.midX)

        let rolesSummary = Set((primaryProbes + fallbackProbes).compactMap(\.role))
            .sorted().joined(separator: ",")
        log.notice("""
            move start: app=\(movable.appName, privacy: .public) \
            frame=(\(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))) \
            buttons=\(buttons.count) candidates=\(points.count) roles=[\(rolesSummary, privacy: .public)]
            """)

        guard !points.isEmpty else {
            return fail("no safe title-bar grab point found", .dragFailed, callbacks.onFailure)
        }
        let cursor = CGEvent(source: nil)?.location ?? frame.origin
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0.0
        tryTitleBarDrag(
            remaining: points[...],
            source: source,
            movable: movable,
            originalOrigin: frame.origin,
            cursor: cursor,
            target: target,
            destination: destination,
            behavior: behavior,
            callbacks: callbacks)
    }

    private func tryTitleBarDrag(
        remaining: ArraySlice<CGPoint>,
        source: CGEventSource?,
        movable: MovableWindow,
        originalOrigin: CGPoint,
        cursor: CGPoint,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        guard let point = remaining.first, let before = Self.frame(of: movable.window) else {
            CGWarpMouseCursorPosition(cursor)
            return fail("could not establish a title-bar drag", .dragFailed, callbacks.onFailure)
        }
        Self.nextEventNumber += 1
        let eventNumber = Self.nextEventNumber
        let totalDX: CGFloat = before.minX <= 8 ? 20 : (point.x < before.midX ? 20 : -20)
        let totalDY: CGFloat = 12
        let dragEnd = CGPoint(x: point.x + totalDX, y: point.y + totalDY)

        // Do NOT call CGWarpMouseCursorPosition here: it activates macOS's 250ms
        // local-event suppression and silently drops leftMouseDown/leftMouseDragged.
        post(.mouseMoved, at: point, source: source)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            self.post(
                .leftMouseDown, at: point, source: source,
                clickState: 1, eventNumber: eventNumber)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                self.performDragSteps(
                    from: point, totalDX: totalDX, totalDY: totalDY,
                    steps: 4, currentStep: 1, source: source, eventNumber: eventNumber
                ) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                        let after = Self.frame(of: movable.window)
                        guard let after, before.origin != after.origin else {
                            self.log.notice("""
                                probe failed at (\(Int(point.x)),\(Int(point.y))) \
                                origin stayed (\(Int(before.minX)),\(Int(before.minY)))
                                """)
                            self.post(
                                .leftMouseUp, at: dragEnd, source: source,
                                clickState: 1, eventNumber: eventNumber)
                            return self.tryTitleBarDrag(
                                remaining: remaining.dropFirst(),
                                source: source,
                                movable: movable,
                                originalOrigin: originalOrigin,
                                cursor: cursor,
                                target: target,
                                destination: destination,
                                behavior: behavior,
                                callbacks: callbacks)
                        }
                        self.log.notice("""
                            probe grabbed at (\(Int(point.x)),\(Int(point.y))) \
                            moved to (\(Int(after.minX)),\(Int(after.minY)))
                            """)
                        self.completeSameDisplaySwitch(
                            movable: movable, source: source, eventNumber: eventNumber,
                            originalOrigin: originalOrigin, drag: dragEnd, cursor: cursor,
                            target: target, destination: destination,
                            behavior: behavior, callbacks: callbacks)
                    }
                }
            }
        }
    }

    private func performDragSteps(
        from start: CGPoint,
        totalDX: CGFloat,
        totalDY: CGFloat,
        steps: Int,
        currentStep: Int,
        source: CGEventSource?,
        eventNumber: Int64,
        completion: @escaping () -> Void
    ) {
        let fraction = CGFloat(currentStep) / CGFloat(steps)
        let pos = CGPoint(x: start.x + totalDX * fraction, y: start.y + totalDY * fraction)
        let stepDX = Int64((totalDX / CGFloat(steps)).rounded())
        let stepDY = Int64((totalDY / CGFloat(steps)).rounded())
        post(
            .leftMouseDragged, at: pos, source: source,
            deltaX: stepDX, deltaY: stepDY, clickState: 1, eventNumber: eventNumber)
        if currentStep >= steps {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.015) {
            self.performDragSteps(
                from: start, totalDX: totalDX, totalDY: totalDY,
                steps: steps, currentStep: currentStep + 1,
                source: source, eventNumber: eventNumber, completion: completion)
        }
    }

    private func completeSameDisplaySwitch(
        movable: MovableWindow,
        source: CGEventSource?,
        eventNumber: Int64,
        originalOrigin: CGPoint,
        drag: CGPoint,
        cursor: CGPoint,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        waitForSpaceChange(onChange: {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) {
                self.release(at: drag, source: source, eventNumber: eventNumber, restoring: cursor)
                Self.setPosition(originalOrigin, on: movable.window)
                guard Self.spaceIDs(of: movable.windowID)?.contains(destination) == true else {
                    self.log.error("move window: window did not land on requested desktop")
                    callbacks.onFailure(.verificationFailed)
                    return
                }
                if behavior == .stayOnCurrent {
                    callbacks.returnToSource()
                }
                callbacks.onSuccess(movable.sourceSpaceID, target.spaceID)
            }
        }, onTimeout: {
            self.release(at: drag, source: source, eventNumber: eventNumber, restoring: cursor)
            Self.setPosition(originalOrigin, on: movable.window)
            self.fail("space did not change", .timeout, callbacks.onFailure)
        })
        if !callbacks.switchToTarget() {
            cancelWait()
            release(at: drag, source: source, eventNumber: eventNumber, restoring: cursor)
            Self.setPosition(originalOrigin, on: movable.window)
            fail("could not switch to target space", .missingShortcut, callbacks.onFailure)
        }
    }

    // MARK: - Cross-display moves

    private func moveToActiveOtherDisplay(
        _ movable: MovableWindow,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        guard repositionWindow(movable, toDisplayID: target.displayID) else {
            return fail("failed to reposition window to target display", .repositionFailed, callbacks.onFailure)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            self.isMoving = false
            guard let spaces = Self.spaceIDs(of: movable.windowID), spaces.contains(destination) else {
                self.log.error("move window: cross-display window did not land on target space")
                callbacks.onFailure(.verificationFailed)
                return
            }
            if behavior == .follow {
                Self.focusWindow(movable)
            }
            callbacks.onSuccess(movable.sourceSpaceID, target.spaceID)
        }
    }

    private func moveToInactiveOtherDisplay(
        _ movable: MovableWindow,
        target: Space,
        destination: UInt64,
        behavior: MoveBehavior,
        callbacks: MoveCallbacks
    ) {
        waitForSpaceChange(onChange: {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay) {
                guard self.repositionWindow(movable, toDisplayID: target.displayID) else {
                    return self.fail(
                        "failed to reposition window after display space switch",
                        .repositionFailed, callbacks.onFailure)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                    self.isMoving = false
                    guard let spaces = Self.spaceIDs(of: movable.windowID),
                          spaces.contains(destination) else {
                        self.log.error("move window: cross-display move verification failed")
                        callbacks.onFailure(.verificationFailed)
                        return
                    }
                    if behavior == .follow {
                        Self.focusWindow(movable)
                    } else {
                        callbacks.returnToSource()
                    }
                    callbacks.onSuccess(movable.sourceSpaceID, target.spaceID)
                }
            }
        }, onTimeout: {
            self.fail("target display space did not change", .timeout, callbacks.onFailure)
        })
        if !callbacks.switchToTarget() {
            cancelWait()
            fail("could not switch target display space", .missingShortcut, callbacks.onFailure)
        }
    }

    private func repositionWindow(_ movable: MovableWindow, toDisplayID targetDisplayID: String) -> Bool {
        guard let currentFrame = Self.frame(of: movable.window),
              let targetVisible = Self.displayVisibleAXFrame(for: targetDisplayID)
        else { return false }
        let sourceBounds: CGRect
        if let srcID = movable.sourceDisplayID,
           let cgID = WorkspaceWindowInventory.cgDisplayID(for: srcID) {
            sourceBounds = CGDisplayBounds(cgID)
        } else {
            sourceBounds = currentFrame
        }
        let targetOrigin = Self.repositionedOrigin(
            windowFrame: currentFrame, from: sourceBounds, to: targetVisible)
        let clampedSize = CGSize(
            width: min(currentFrame.width, targetVisible.width),
            height: min(currentFrame.height, targetVisible.height))
        if clampedSize != currentFrame.size {
            Self.setSize(clampedSize, on: movable.window)
        }
        return Self.setPosition(targetOrigin, on: movable.window)
    }

    private static func displayVisibleAXFrame(for displayIdentifier: String) -> CGRect? {
        guard let cgID = WorkspaceWindowInventory.cgDisplayID(for: displayIdentifier) else { return nil }
        let primaryHeight = NSScreen.screens.first(where: { screen in
            let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return num.map { CGDirectDisplayID($0.uint32Value) == CGMainDisplayID() } ?? false
        })?.frame.height ?? CGDisplayBounds(CGMainDisplayID()).height

        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == cgID {
                return axRect(fromVisibleFrame: screen.visibleFrame, primaryScreenHeight: primaryHeight)
            }
        }
        return CGDisplayBounds(cgID)
    }

    // MARK: - Event & timing helpers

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

    private static func spaceIDs(of windowID: CGWindowID) -> [UInt64]? {
        let windows = [NSNumber(value: windowID)] as CFArray
        // kCGSAllSpacesMask includes on-screen and off-screen desktops.
        let ids = CGSCopySpacesForWindows(_CGSDefaultConnection(), 7, windows)?.takeRetainedValue() as? [NSNumber]
        return ids?.map { $0.uint64Value }
    }

    private func release(
        at point: CGPoint,
        source: CGEventSource?,
        eventNumber: Int64,
        restoring cursor: CGPoint
    ) {
        post(.leftMouseUp, at: point, source: source, clickState: 1, eventNumber: eventNumber)
        CGWarpMouseCursorPosition(cursor)
        isMoving = false
    }

    private func fail(_ reason: String, _ failure: MoveFailure, _ onFailure: (MoveFailure) -> Void) {
        log.error("move window: \(reason, privacy: .public)")
        isMoving = false
        onFailure(failure)
    }

    private func post(
        _ type: CGEventType,
        at point: CGPoint,
        source: CGEventSource?,
        deltaX: Int64 = 0,
        deltaY: Int64 = 0,
        clickState: Int64 = 0,
        eventNumber: Int64 = 0
    ) {
        let event = CGEvent(
            mouseEventSource: source,
            mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.flags = []
        event?.timestamp = mach_absolute_time()
        event?.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event?.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        if clickState > 0 {
            event?.setIntegerValueField(.mouseEventClickState, value: clickState)
        }
        if eventNumber > 0 {
            event?.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        }
        if type == .leftMouseDown || type == .leftMouseDragged {
            event?.setDoubleValueField(.mouseEventPressure, value: 1.0)
        }
        event?.post(tap: .cgSessionEventTap)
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

    private static func focusWindow(_ movable: MovableWindow) {
        AXUIElementPerformAction(movable.window, kAXRaiseAction as CFString)
        var pid: pid_t = 0
        if AXUIElementGetPid(movable.app, &pid) == .success {
            NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateIgnoringOtherApps])
        }
    }

    @discardableResult
    private static func setPosition(_ origin: CGPoint, on window: AXUIElement) -> Bool {
        var mutable = origin
        guard let value = AXValueCreate(.cgPoint, &mutable) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    @discardableResult
    private static func setSize(_ size: CGSize, on window: AXUIElement) -> Bool {
        var mutable = size
        guard let value = AXValueCreate(.cgSize, &mutable) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    private static func element(_ parent: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(parent, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement) // swiftlint:disable:this force_cast
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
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
