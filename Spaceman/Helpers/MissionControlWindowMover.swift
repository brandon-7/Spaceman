//
//  MissionControlWindowMover.swift
//  Spaceman
//
//  Moves any window (native AppKit, Electron, Chromium, custom-chrome) to
//  another Space by driving macOS Mission Control via WindowManager's
//  Accessibility tree. Works uniformly on macOS 27+ without hitting SkyLight's
//  `performWindowDragWithEvent:` restriction and without requiring
//  "Switch to Desktop N" keyboard shortcuts.
//

import Cocoa
import os.log

final class MissionControlWindowMover {
    private let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "mcMover")
    private static var nextEventNumber: Int64 = 500
    private static let axTimeout: Float = 0.15
    private static let openPollInterval: TimeInterval = 0.05
    private static let openTimeout: TimeInterval = 1.5
    /// EnterMissionControl-Discrete takes ~460ms on macOS 27; wait cleanly past it before grabbing.
    private static let enterAnimationDelay: TimeInterval = 0.58
    /// exposeRevealSpacesBarThumbnails takes ~600ms once the dragged window reaches the Spaces Bar.
    private static let barExpandDelay: TimeInterval = 0.68
    /// Hold briefly over the expanded target Space so Mission Control highlights the drop target.
    private static let dropHoverDelay: TimeInterval = 0.26
    /// Drop-into-space fly animation takes ~500–550ms before CGSCopySpacesForWindows updates.
    private static let dropCommitTimeout: TimeInterval = 1.15
    private static let dropCommitPollInterval: TimeInterval = 0.05

    struct ThumbnailCandidate: Equatable {
        let role: String
        let identifier: String
        let title: String
        let description: String
        let frame: CGRect
    }

    struct SpaceButtonInfo: Equatable {
        let title: String
        let description: String
        let frame: CGRect
    }

    // MARK: - Pure matching & geometry (unit-testable)

    /// Pick the Mission Control window thumbnail matching the captured window.
    static func matchWindowThumbnailIndex(
        bundleID: String?,
        appName: String,
        windowTitle: String?,
        sourceSpaceID: String,
        candidates: [ThumbnailCandidate]
    ) -> Int? {
        let trimmedTitle = windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expectedID = bundleID.map { "\($0).space.\(sourceSpaceID)" }

        var bestIndex: Int?
        var bestScore = 0
        var bestArea: CGFloat = 0

        for (index, cand) in candidates.enumerated() {
            var score = 0
            if let expectedID, cand.identifier == expectedID {
                score += 80
            } else if let bundleID, !bundleID.isEmpty,
                      cand.identifier.localizedCaseInsensitiveContains(bundleID) {
                score += 50
            }

            if !trimmedTitle.isEmpty {
                if cand.title == trimmedTitle {
                    score += 45
                } else if cand.title.localizedCaseInsensitiveContains(trimmedTitle)
                            || trimmedTitle.localizedCaseInsensitiveContains(cand.title),
                          !cand.title.isEmpty {
                    score += 25
                }
            }

            if score == 0, !appName.isEmpty,
               cand.title.localizedCaseInsensitiveContains(appName)
                || cand.description.localizedCaseInsensitiveContains(appName) {
                score += 20
            }

            let area = cand.frame.width * cand.frame.height
            if score > bestScore || (score == bestScore && score > 0 && area > bestArea) {
                bestScore = score
                bestArea = area
                bestIndex = index
            }
        }
        return bestIndex
    }

    /// Match the target Space to one of the Spaces Bar buttons on its display.
    static func matchSpaceButtonIndex(
        target: Space,
        spacesOnDisplay: [Space],
        buttons: [SpaceButtonInfo]
    ) -> Int? {
        if buttons.count == spacesOnDisplay.count,
           let idx = spacesOnDisplay.firstIndex(where: { $0.spaceID == target.spaceID }) {
            return idx
        }
        let desktops = spacesOnDisplay.filter { !$0.isFullScreen }
        if let desktopOrdinal = desktops.firstIndex(where: { $0.spaceID == target.spaceID }) {
            let expectedTitle = "Desktop \(desktopOrdinal + 1)"
            if let idx = buttons.firstIndex(where: { $0.title == expectedTitle }) {
                return idx
            }
        }
        if !target.spaceName.isEmpty,
           let idx = buttons.firstIndex(where: {
               $0.title.localizedCaseInsensitiveCompare(target.spaceName) == .orderedSame
           }) {
            return idx
        }
        return nil
    }

    /// Grab point at the center of a window thumbnail (AXPosition is top-left).
    static func thumbnailGrabPoint(for frame: CGRect) -> CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }

    /// Drop point for a Spaces Bar button. On macOS 27+, WindowManager reports AXPosition
    /// as the thumbnail center; on earlier macOS (Dock), AXPosition is top-left.
    static func spaceDropPoint(for frame: CGRect, isWindowManager: Bool) -> CGPoint {
        if isWindowManager {
            return CGPoint(x: frame.minX, y: frame.minY)
        }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    // MARK: - Live Mission Control move

    func move(
        _ movable: WindowMover.MovableWindow,
        to target: Space,
        spaces: [Space],
        behavior: WindowMover.MoveBehavior,
        onComplete: @escaping (Bool) -> Void
    ) {
        let cursor = CGEvent(source: nil)?.location ?? movable.frame.origin
        let source = CGEventSource(stateID: .combinedSessionState)
        source?.localEventsSuppressionInterval = 0.0

        log.notice("""
            mc move start: app=\(movable.appName, privacy: .public) \
            bundle=\(movable.bundleIdentifier ?? "nil", privacy: .public) \
            targetSpace=\(target.spaceNumber) id=\(target.spaceID, privacy: .public)
            """)

        if missionControlRoot() == nil {
            openMissionControl()
        }
        let deadline = Date().addingTimeInterval(Self.openTimeout)
        pollForMissionControl(
            movable: movable, target: target, spaces: spaces,
            behavior: behavior, cursor: cursor, source: source,
            deadline: deadline, onComplete: onComplete)
    }

    private func openMissionControl() {
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
    }

    private func pollForMissionControl(
        movable: WindowMover.MovableWindow,
        target: Space,
        spaces: [Space],
        behavior: WindowMover.MoveBehavior,
        cursor: CGPoint,
        source: CGEventSource?,
        deadline: Date,
        onComplete: @escaping (Bool) -> Void
    ) {
        if let layout = inspectMissionControl(movable: movable, target: target, spaces: spaces) {
            // Wait cleanly past EnterMissionControl-Discrete (~460ms) so the window thumbnails
            // are stationary before we grab and drag into the Spaces Bar.
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.enterAnimationDelay) { [weak self] in
                guard let self else { return }
                let ready = self.inspectMissionControl(
                    movable: movable, target: target, spaces: spaces) ?? layout
                self.performMissionControlDrag(
                    ready, movable: movable, target: target, spaces: spaces,
                    behavior: behavior, cursor: cursor, source: source, onComplete: onComplete)
            }
            return
        }

        if Date() >= deadline {
            logMissionControlTreeSnapshot()
            log.error("mc move: timed out waiting for Mission Control thumbnails")
            closeMissionControl(source: source)
            onComplete(false)
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.openPollInterval) { [weak self] in
            self?.pollForMissionControl(
                movable: movable, target: target, spaces: spaces,
                behavior: behavior, cursor: cursor, source: source,
                deadline: deadline, onComplete: onComplete)
        }
    }

    private struct ResolvedLayout {
        let isWindowManager: Bool
        let grabPoint: CGPoint
        let dropPoint: CGPoint
        let spaceFrame: CGRect
        let targetButton: AXUIElement
        let matchedCandidate: ThumbnailCandidate
    }

    private func inspectMissionControl(
        movable: WindowMover.MovableWindow,
        target: Space,
        spaces: [Space]
    ) -> ResolvedLayout? {
        guard let root = missionControlRoot() else { return nil }
        let isWM = root.isWindowManager

        let displays = findDisplayGroups(in: root.element, isWindowManager: isWM)
        guard !displays.isEmpty else { return nil }

        // Collect all window thumbnails and pick the Spaces Bar matching target.displayID.
        var allCandidates: [(element: AXUIElement, info: ThumbnailCandidate)] = []
        var barsByDisplay: [[(element: AXUIElement, info: SpaceButtonInfo)]] = []

        for display in displays {
            let spaceBar = findSpacesBar(in: display, isWindowManager: isWM)
            let buttons = spaceBar.map(collectSpaceButtons(in:)) ?? []
            if !buttons.isEmpty {
                barsByDisplay.append(buttons)
            }
            allCandidates += collectWindowThumbnails(in: display, excluding: spaceBar)
        }

        let targetButtons = selectSpacesBar(
            from: barsByDisplay, forDisplayID: target.displayID, isWindowManager: isWM)
        let targetDisplaySpaces = spaces.filter { $0.displayID == target.displayID }
        guard let spaceIdx = Self.matchSpaceButtonIndex(
            target: target,
            spacesOnDisplay: targetDisplaySpaces,
            buttons: targetButtons.map(\.info))
        else { return nil }

        guard let thumbIdx = Self.matchWindowThumbnailIndex(
            bundleID: movable.bundleIdentifier,
            appName: movable.appName,
            windowTitle: movable.windowTitle,
            sourceSpaceID: movable.sourceSpaceID,
            candidates: allCandidates.map(\.info))
        else { return nil }

        let matched = allCandidates[thumbIdx]
        let spaceBtn = targetButtons[spaceIdx]
        return ResolvedLayout(
            isWindowManager: isWM,
            grabPoint: Self.thumbnailGrabPoint(for: matched.info.frame),
            dropPoint: Self.spaceDropPoint(for: spaceBtn.info.frame, isWindowManager: isWM),
            spaceFrame: spaceBtn.info.frame,
            targetButton: spaceBtn.element,
            matchedCandidate: matched.info)
    }

    private func performMissionControlDrag(
        _ layout: ResolvedLayout,
        movable: WindowMover.MovableWindow,
        target: Space,
        spaces: [Space],
        behavior: WindowMover.MoveBehavior,
        cursor: CGPoint,
        source: CGEventSource?,
        onComplete: @escaping (Bool) -> Void
    ) {
        Self.nextEventNumber += 1
        let eventNumber = Self.nextEventNumber
        let grab = layout.grabPoint
        let drop = layout.dropPoint
        let needsExpand = layout.spaceFrame.height < 60

        let thumbFrame = layout.matchedCandidate.frame
        log.notice("""
            mc drag: id=\(layout.matchedCandidate.identifier, privacy: .public) \
            thumb=(\(Int(thumbFrame.minX)),\(Int(thumbFrame.minY)) \
            \(Int(thumbFrame.width))x\(Int(thumbFrame.height))) \
            grab=(\(Int(grab.x)),\(Int(grab.y))) drop=(\(Int(drop.x)),\(Int(drop.y)))
            """)

        postMouse(.mouseMoved, at: grab, source: source)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            self.postMouse(
                .leftMouseDown, at: grab, source: source,
                clickState: 1, eventNumber: eventNumber)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                self.dragSmoothly(
                    from: grab, to: drop, steps: 12, current: 1,
                    source: source, eventNumber: eventNumber
                ) {
                    let expandDelay: TimeInterval = needsExpand ? Self.barExpandDelay : 0.16
                    DispatchQueue.main.asyncAfter(deadline: .now() + expandDelay) {
                        let finalRef = self.refreshedSpaceTarget(
                            target: target, spaces: spaces, isWindowManager: layout.isWindowManager)
                        let finalDrop = finalRef?.point ?? drop
                        let finalButton = finalRef?.button ?? layout.targetButton
                        self.log.notice(
                            "mc drop: finalDrop=(\(Int(finalDrop.x)),\(Int(finalDrop.y)))")
                        let release = {
                            DispatchQueue.main.asyncAfter(deadline: .now() + Self.dropHoverDelay) {
                                self.postMouse(
                                    .leftMouseUp, at: finalDrop, source: source,
                                    clickState: 1, eventNumber: eventNumber)
                                self.finishMissionControlMove(
                                    targetButton: finalButton, movable: movable, target: target,
                                    behavior: behavior, cursor: cursor, source: source,
                                    onComplete: onComplete)
                            }
                        }
                        if hypot(finalDrop.x - drop.x, finalDrop.y - drop.y) > 4 {
                            self.dragSmoothly(
                                from: drop, to: finalDrop, steps: 6, current: 1,
                                source: source, eventNumber: eventNumber, completion: release)
                        } else {
                            release()
                        }
                    }
                }
            }
        }
    }

    private func finishMissionControlMove(
        targetButton: AXUIElement,
        movable: WindowMover.MovableWindow,
        target: Space,
        behavior: WindowMover.MoveBehavior,
        cursor: CGPoint,
        source: CGEventSource?,
        onComplete: @escaping (Bool) -> Void
    ) {
        let destination = UInt64(target.spaceID)
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(Self.dropCommitTimeout)
        // WindowManager animates the dropped window flying into the target Space for ~500-550ms
        // before updating CGSCopySpacesForWindows; pressing Escape earlier cancels the drop.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.pollForDropCommit(
                destination: destination, targetButton: targetButton, movable: movable,
                behavior: behavior, cursor: cursor, source: source,
                startedAt: startedAt, deadline: deadline, onComplete: onComplete)
        }
    }

    private func pollForDropCommit(
        destination: UInt64?,
        targetButton: AXUIElement,
        movable: WindowMover.MovableWindow,
        behavior: WindowMover.MoveBehavior,
        cursor: CGPoint,
        source: CGEventSource?,
        startedAt: Date,
        deadline: Date,
        onComplete: @escaping (Bool) -> Void
    ) {
        let currentSpaces = Self.spaceIDs(of: movable.windowID) ?? []
        let landed = destination.map { currentSpaces.contains($0) } ?? false

        if landed || Date() >= deadline {
            let commitMs = Int(Date().timeIntervalSince(startedAt) * 1000)
            if landed && behavior == .follow {
                AXUIElementPerformAction(targetButton, kAXPressAction as CFString)
            } else {
                closeMissionControl(source: source)
            }
            CGWarpMouseCursorPosition(cursor)

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                let finalSpaces = Self.spaceIDs(of: movable.windowID) ?? []
                let confirmed = landed || (destination.map { finalSpaces.contains($0) } ?? false)
                let spacesText = finalSpaces.map(String.init).joined(separator: ",")
                self.log.notice("""
                    mc move result: landed=\(confirmed) commitMs=\(commitMs) \
                    windowSpaces=[\(spacesText, privacy: .public)]
                    """)
                onComplete(confirmed)
            }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dropCommitPollInterval) { [weak self] in
            self?.pollForDropCommit(
                destination: destination, targetButton: targetButton, movable: movable,
                behavior: behavior, cursor: cursor, source: source,
                startedAt: startedAt, deadline: deadline, onComplete: onComplete)
        }
    }

    private func refreshedSpaceTarget(
        target: Space, spaces: [Space], isWindowManager: Bool
    ) -> (button: AXUIElement, point: CGPoint, frame: CGRect)? {
        guard let root = missionControlRoot() else { return nil }
        let displays = findDisplayGroups(in: root.element, isWindowManager: isWindowManager)
        let targetDisplaySpaces = spaces.filter { $0.displayID == target.displayID }
        var barsByDisplay: [[(element: AXUIElement, info: SpaceButtonInfo)]] = []
        for display in displays {
            guard let bar = findSpacesBar(in: display, isWindowManager: isWindowManager) else { continue }
            let buttons = collectSpaceButtons(in: bar)
            if !buttons.isEmpty {
                barsByDisplay.append(buttons)
            }
        }
        let buttons = selectSpacesBar(
            from: barsByDisplay, forDisplayID: target.displayID, isWindowManager: isWindowManager)
        guard let idx = Self.matchSpaceButtonIndex(
            target: target, spacesOnDisplay: targetDisplaySpaces, buttons: buttons.map(\.info))
        else { return nil }
        let rect = buttons[idx].info.frame
        let point = Self.spaceDropPoint(for: rect, isWindowManager: isWindowManager)
        return (buttons[idx].element, point, rect)
    }

    /// Pick the Spaces Bar whose buttons sit on the display matching `displayID`.
    private func selectSpacesBar(
        from bars: [[(element: AXUIElement, info: SpaceButtonInfo)]],
        forDisplayID displayID: String,
        isWindowManager: Bool
    ) -> [(element: AXUIElement, info: SpaceButtonInfo)] {
        guard bars.count > 1,
              let cgID = WorkspaceWindowInventory.cgDisplayID(for: displayID)
        else {
            return bars.first ?? []
        }
        let targetBounds = CGDisplayBounds(cgID)
        if let matched = bars.first(where: { buttons in
            guard let first = buttons.first else { return false }
            let point = Self.spaceDropPoint(for: first.info.frame, isWindowManager: isWindowManager)
            return targetBounds.contains(point)
        }) {
            return matched
        }
        return bars.first ?? []
    }

    private func closeMissionControl(source: CGEventSource?) {
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false)
        keyDown?.post(tap: .cgSessionEventTap)
        keyUp?.post(tap: .cgSessionEventTap)
    }

    private func dragSmoothly(
        from start: CGPoint,
        to end: CGPoint,
        steps: Int,
        current: Int,
        source: CGEventSource?,
        eventNumber: Int64,
        completion: @escaping () -> Void
    ) {
        let fraction = CGFloat(current) / CGFloat(steps)
        let pos = CGPoint(
            x: start.x + (end.x - start.x) * fraction,
            y: start.y + (end.y - start.y) * fraction)
        let stepDX = Int64(((end.x - start.x) / CGFloat(steps)).rounded())
        let stepDY = Int64(((end.y - start.y) / CGFloat(steps)).rounded())
        postMouse(
            .leftMouseDragged, at: pos, source: source,
            deltaX: stepDX, deltaY: stepDY, clickState: 1, eventNumber: eventNumber)
        if current >= steps {
            completion()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
            self.dragSmoothly(
                from: start, to: end, steps: steps, current: current + 1,
                source: source, eventNumber: eventNumber, completion: completion)
        }
    }

    private func postMouse(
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

    // MARK: - AX Tree Inspection

    private func missionControlRoot() -> (element: AXUIElement, isWindowManager: Bool)? {
        if let app = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.WindowManager").first {
            let elem = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(elem, Self.axTimeout)
            if !findDisplayGroups(in: elem, isWindowManager: true).isEmpty {
                return (elem, true)
            }
        }
        if let dock = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.dock").first {
            let elem = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(elem, Self.axTimeout)
            if !findDisplayGroups(in: elem, isWindowManager: false).isEmpty {
                return (elem, false)
            }
        }
        return nil
    }

    private func findDisplayGroups(in root: AXUIElement, isWindowManager: Bool) -> [AXUIElement] {
        if isWindowManager {
            return children(of: root).filter { stringAttr($0, kAXIdentifierAttribute) == "mc.display" }
        }
        return children(of: root).filter { stringAttr($0, kAXTitleAttribute) == "Mission Control" }
    }

    private func findSpacesBar(in display: AXUIElement, isWindowManager: Bool) -> AXUIElement? {
        var found: AXUIElement?
        func walk(_ element: AXUIElement, depth: Int) {
            guard found == nil, depth <= 3 else { return }
            for child in children(of: element) {
                let match = isWindowManager
                    ? stringAttr(child, kAXIdentifierAttribute) == "mc.spaces"
                    : stringAttr(child, kAXTitleAttribute) == "Spaces Bar"
                if match { found = child; return }
                walk(child, depth: depth + 1)
            }
        }
        walk(display, depth: 0)
        return found
    }

    private func collectSpaceButtons(in bar: AXUIElement) -> [(element: AXUIElement, info: SpaceButtonInfo)] {
        for list in children(of: bar) {
            let buttons = children(of: list).compactMap { btn -> (AXUIElement, SpaceButtonInfo)? in
                guard let rect = frame(of: btn) else { return nil }
                let info = SpaceButtonInfo(
                    title: stringAttr(btn, kAXTitleAttribute) ?? "",
                    description: stringAttr(btn, kAXDescriptionAttribute) ?? "",
                    frame: rect)
                return (btn, info)
            }
            if !buttons.isEmpty { return buttons }
        }
        return []
    }

    private func collectWindowThumbnails(
        in display: AXUIElement, excluding spaceBar: AXUIElement?
    ) -> [(element: AXUIElement, info: ThumbnailCandidate)] {
        var results: [(AXUIElement, ThumbnailCandidate)] = []
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= 4 else { return }
            for child in children(of: element) {
                if let spaceBar, CFEqual(child, spaceBar) { continue }
                let ident = stringAttr(child, kAXIdentifierAttribute) ?? ""
                if ident == "mc.spaces" || ident == "mc.spaces.list" { continue }
                let role = stringAttr(child, kAXRoleAttribute) ?? ""
                let title = stringAttr(child, kAXTitleAttribute) ?? ""
                let desc = stringAttr(child, kAXDescriptionAttribute) ?? ""
                if let rect = frame(of: child), rect.width >= 30, rect.height >= 30,
                   role == "AXButton" || role == "AXWindow" || !ident.isEmpty {
                    let info = ThumbnailCandidate(
                        role: role, identifier: ident, title: title,
                        description: desc, frame: rect)
                    results.append((child, info))
                }
                walk(child, depth: depth + 1)
            }
        }
        walk(display, depth: 0)
        return results
    }

    private func logMissionControlTreeSnapshot() {
        guard let root = missionControlRoot() else {
            log.notice("mc snapshot: no WindowManager or Dock Mission Control root found")
            return
        }
        let displays = findDisplayGroups(in: root.element, isWindowManager: root.isWindowManager)
        log.notice("mc snapshot: isWM=\(root.isWindowManager) displays=\(displays.count)")
        for (idx, disp) in displays.enumerated() {
            let kids = children(of: disp).prefix(15).map { child -> String in
                let role = stringAttr(child, kAXRoleAttribute) ?? "?"
                let ident = stringAttr(child, kAXIdentifierAttribute) ?? ""
                let title = stringAttr(child, kAXTitleAttribute) ?? ""
                let rect = frame(of: child).map {
                    "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))"
                } ?? "nil"
                return "\(role)[id=\(ident),t=\(title),f=\(rect)]"
            }.joined(separator: " | ")
            log.notice("mc display[\(idx)]: \(kids, privacy: .public)")
        }
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AXUIElement]
        else { return [] }
        return array
    }

    private func stringAttr(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success
        else { return nil }
        return value as? String
    }

    private func frame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable force_cast
        AXValueGetValue(posRef as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        // swiftlint:enable force_cast
        return CGRect(origin: pos, size: size)
    }

    private static func spaceIDs(of windowID: CGWindowID) -> [UInt64]? {
        let windows = [NSNumber(value: windowID)] as CFArray
        let ids = CGSCopySpacesForWindows(_CGSDefaultConnection(), 7, windows)?
            .takeRetainedValue() as? [NSNumber]
        return ids?.map(\.uint64Value)
    }
}
