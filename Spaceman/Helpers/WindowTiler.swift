//
//  WindowTiler.swift
//  Spaceman
//
//  General-purpose Accessibility window tiler for any monitor/Space:
//  - Tile all visible windows on the focused monitor (cycling Auto Grid ->
//    Master + Stack -> Columns -> Rows on repeated hotkey presses).
//  - Zoom / Unzoom the currently focused window back to its prior tile frame.
//

import Cocoa
import os.log
import SwiftUI

final class WindowTiler {
    private static let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "windowTiler")
    private static let cycleWindow: TimeInterval = 8.0
    private static let minTileableWidth: CGFloat = 180
    private static let minTileableHeight: CGFloat = 120
    static let layoutCycleOrder: [RemoteTmuxLayout] = [.autoGrid, .masterStack, .columns, .rows]

    private struct CandidateWindow {
        let element: AXUIElement
        let windowID: CGWindowID
        let pid: pid_t
        let frame: CGRect
        let isFocused: Bool
    }

    private var lastTileDisplayID: String?
    private var lastTileTime: Date = .distantPast
    private var lastLayoutIndex: Int = -1
    private var savedZoomFrames: [CGWindowID: CGRect] = [:]
    private var toastPanel: NSPanel?
    private var toastDismissWorkItem: DispatchWorkItem?

    // MARK: - Pure Testable Helpers

    static func nextCycleLayout(
        lastDisplayID: String?,
        currentDisplayID: String,
        lastTime: Date,
        now: Date,
        lastIndex: Int
    ) -> (layout: RemoteTmuxLayout, index: Int) {
        let shouldAdvance = lastDisplayID == currentDisplayID
            && now.timeIntervalSince(lastTime) <= cycleWindow
            && lastIndex >= 0
        let nextIndex = shouldAdvance ? (lastIndex + 1) % layoutCycleOrder.count : 0
        return (layoutCycleOrder[nextIndex], nextIndex)
    }

    static func isApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat = 28) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    /// Parse a user/AppleScript layout name such as `"grid"`, `"master"`, `"columns"`, `"rows"`.
    static func parseLayoutName(_ raw: String?) -> RemoteTmuxLayout? {
        guard let raw else { return nil }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "grid", "autogrid", "auto", "auto grid":
            return .autoGrid
        case "master", "masterstack", "master+stack", "master + stack":
            return .masterStack
        case "columns", "cols", "column":
            return .columns
        case "rows", "row":
            return .rows
        default:
            return nil
        }
    }

    // MARK: - Tile Current Monitor

    /// Tile all visible standard windows on the focused monitor's active Space.
    /// When `explicitLayout` is nil, repeated presses within 8 seconds cycle layouts.
    @discardableResult
    func tileFocusedMonitor(
        spaces: [Space],
        explicitLayout: RemoteTmuxLayout? = nil
    ) -> Bool {
        guard AXIsProcessTrusted() else {
            showToast("Grant Accessibility to tile windows", on: NSScreen.main)
            return false
        }

        let focusedWin = focusedAXWindow()
        guard let targetScreen = resolveTargetScreen(focusedWindowFrame: focusedWin?.frame) else {
            return false
        }
        let targetDisplayID = Self.displayUUID(for: targetScreen) ?? "unknown"
        let activeSpaceID = spaces.first(where: {
            $0.displayID == targetDisplayID && $0.isCurrentSpace
        })?.spaceID

        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0
        let axBounds = RemoteTmuxTileCalculator.axVisibleFrame(
            visibleFrame: targetScreen.visibleFrame,
            primaryScreenHeight: primaryHeight
        )

        let candidates = collectVisibleWindows(
            in: axBounds,
            activeSpaceID: activeSpaceID,
            focusedWindowID: focusedWin?.windowID
        )
        guard !candidates.isEmpty else {
            showToast("No tileable windows on \(targetScreen.localizedName)", on: targetScreen)
            return false
        }

        let chosenLayout: RemoteTmuxLayout
        if let explicitLayout {
            chosenLayout = explicitLayout
            lastLayoutIndex = Self.layoutCycleOrder.firstIndex(of: explicitLayout) ?? 0
        } else {
            let next = Self.nextCycleLayout(
                lastDisplayID: lastTileDisplayID,
                currentDisplayID: targetDisplayID,
                lastTime: lastTileTime,
                now: Date(),
                lastIndex: lastLayoutIndex
            )
            chosenLayout = next.layout
            lastLayoutIndex = next.index
        }
        lastTileDisplayID = targetDisplayID
        lastTileTime = Date()

        let frames = RemoteTmuxTileCalculator.computeFrames(
            count: candidates.count,
            in: axBounds,
            layout: chosenLayout
        )
        guard frames.count == candidates.count else { return false }

        // Clear any saved zoom state for tiled windows since they now have fresh tile frames.
        for candidate in candidates {
            savedZoomFrames.removeValue(forKey: candidate.windowID)
        }

        for (candidate, frame) in zip(candidates, frames) {
            Self.applyFrame(frame, to: candidate.element)
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.16) {
            for (candidate, frame) in zip(candidates, frames) {
                Self.applyFrame(frame, to: candidate.element)
            }
        }

        Self.log.notice(
            """
            tiled count=\(candidates.count, privacy: .public) layout=\(chosenLayout.rawValue, privacy: .public) \
            screen=\(targetScreen.localizedName, privacy: .public)
            """
        )

        let countWord = candidates.count == 1 ? "1 window" : "\(candidates.count) windows"
        showToast("Tiled \(countWord) · \(chosenLayout.displayName)", on: targetScreen)
        return true
    }

    // MARK: - Zoom / Unzoom Focused Window

    @discardableResult
    func toggleZoomFocusedWindow() -> Bool {
        guard AXIsProcessTrusted() else {
            showToast("Grant Accessibility to zoom windows", on: NSScreen.main)
            return false
        }
        guard let focused = focusedAXWindow(),
              let targetScreen = resolveTargetScreen(focusedWindowFrame: focused.frame)
        else {
            return false
        }

        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0
        let axBounds = RemoteTmuxTileCalculator.axVisibleFrame(
            visibleFrame: targetScreen.visibleFrame,
            primaryScreenHeight: primaryHeight
        )
        let zoomedFrame = RemoteTmuxTileCalculator.computeFrames(
            count: 1, in: axBounds, layout: .autoGrid
        ).first ?? axBounds

        if let priorFrame = savedZoomFrames[focused.windowID],
           Self.isApproximatelyEqual(focused.frame, zoomedFrame, tolerance: 48) {
            savedZoomFrames.removeValue(forKey: focused.windowID)
            Self.applyFrame(priorFrame, to: focused.element)
            showToast("Restored tile", on: targetScreen)
            return true
        }

        savedZoomFrames[focused.windowID] = focused.frame
        Self.applyFrame(zoomedFrame, to: focused.element)
        AXUIElementPerformAction(focused.element, kAXRaiseAction as CFString)
        showToast("Zoomed window", on: targetScreen)
        return true
    }

    // MARK: - Window Discovery

    private func focusedAXWindow() -> CandidateWindow? {
        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return nil }
        let axApp = AXUIElementCreateApplication(frontApp.processIdentifier)
        var winRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
              let winRef, CFGetTypeID(winRef) == AXUIElementGetTypeID()
        else { return nil }
        // swiftlint:disable:next force_cast
        let axWin = winRef as! AXUIElement
        guard let frame = Self.frame(of: axWin) else { return nil }
        var windowID: CGWindowID = 0
        guard _AXUIElementGetWindow(axWin, &windowID) == .success, windowID != 0 else { return nil }
        return CandidateWindow(
            element: axWin,
            windowID: windowID,
            pid: frontApp.processIdentifier,
            frame: frame,
            isFocused: true
        )
    }

    private func resolveTargetScreen(focusedWindowFrame: CGRect?) -> NSScreen? {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.screens.first?.frame.height
            ?? 0

        if let winFrame = focusedWindowFrame {
            let center = CGPoint(x: winFrame.midX, y: winFrame.midY)
            for screen in NSScreen.screens {
                let axFrame = RemoteTmuxTileCalculator.axVisibleFrame(
                    visibleFrame: screen.frame,
                    primaryScreenHeight: primaryHeight
                )
                if axFrame.contains(center) {
                    return screen
                }
            }
        }

        let mouse = NSEvent.mouseLocation
        if let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return mouseScreen
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func collectVisibleWindows(
        in axDisplayBounds: CGRect,
        activeSpaceID: String?,
        focusedWindowID: CGWindowID?
    ) -> [CandidateWindow] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isHidden && $0.processIdentifier != ownPID
        }

        var candidates: [CandidateWindow] = []
        var seenIDs: Set<CGWindowID> = []

        for app in runningApps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let axWindows = windowsRef as? [AXUIElement]
            else { continue }

            for axWin in axWindows {
                if Self.boolAttribute(axWin, kAXMinimizedAttribute) == true { continue }
                if Self.boolAttribute(axWin, "AXFullScreen") == true { continue }
                if let subrole = Self.stringAttribute(axWin, kAXSubroleAttribute),
                   subrole != kAXStandardWindowSubrole as String {
                    continue
                }
                guard let frame = Self.frame(of: axWin),
                      frame.width >= Self.minTileableWidth,
                      frame.height >= Self.minTileableHeight
                else { continue }

                // Window center must lie inside this monitor's bounds.
                let center = CGPoint(x: frame.midX, y: frame.midY)
                guard axDisplayBounds.insetBy(dx: -40, dy: -40).contains(center) else { continue }

                var windowID: CGWindowID = 0
                guard _AXUIElementGetWindow(axWin, &windowID) == .success,
                      windowID != 0,
                      seenIDs.insert(windowID).inserted
                else { continue }

                if let activeSpaceID {
                    let winSpaces = Self.spacesContaining(windowID: windowID)
                    if !winSpaces.isEmpty && !winSpaces.contains(activeSpaceID) {
                        continue
                    }
                }

                candidates.append(CandidateWindow(
                    element: axWin,
                    windowID: windowID,
                    pid: app.processIdentifier,
                    frame: frame,
                    isFocused: windowID == focusedWindowID
                ))
            }
        }

        // Put focused window first (becomes Master in Master+Stack), then sort left-to-right, top-to-bottom.
        return candidates.sorted { lhs, rhs in
            if lhs.isFocused != rhs.isFocused { return lhs.isFocused }
            if abs(lhs.frame.minY - rhs.frame.minY) > 60 {
                return lhs.frame.minY < rhs.frame.minY
            }
            if abs(lhs.frame.minX - rhs.frame.minX) > 20 {
                return lhs.frame.minX < rhs.frame.minX
            }
            return lhs.windowID < rhs.windowID
        }
    }

    // MARK: - HUD Toast

    private func showToast(_ text: String, on screen: NSScreen?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.toastDismissWorkItem?.cancel()
            self.toastPanel?.close()

            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 280, height: 38),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .statusBar
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

            let view = HStack(spacing: 8) {
                Image(systemName: "rectangle.grid.2x2.fill")
                    .font(.system(size: 13))
                    .foregroundColor(.accentColor)
                Text(text)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.2), radius: 10, y: 4)

            let hosting = NSHostingView(rootView: view)
            hosting.frame.size = hosting.fittingSize
            panel.contentView = hosting
            panel.setContentSize(hosting.fittingSize)

            if let visible = (screen ?? NSScreen.main)?.visibleFrame {
                let size = panel.frame.size
                panel.setFrameOrigin(NSPoint(
                    x: visible.midX - size.width / 2,
                    y: visible.minY + 64
                ))
            }

            panel.orderFrontRegardless()
            self.toastPanel = panel

            let work = DispatchWorkItem { [weak self] in
                self?.toastPanel?.close()
                self?.toastPanel = nil
            }
            self.toastDismissWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.35, execute: work)
        }
    }

    // MARK: - AX & Display Helpers

    private static func displayUUID(for screen: NSScreen) -> String? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        let cgid = CGDirectDisplayID(num.uint32Value)
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(cgid)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
    }

    private static func spacesContaining(windowID: CGWindowID) -> Set<String> {
        let conn = _CGSDefaultConnection()
        let list = [NSNumber(value: windowID)] as CFArray
        guard let raw = CGSCopySpacesForWindows(conn, 0x7, list) as? [Any] else { return [] }
        var result: Set<String> = []
        for item in raw {
            if let num = item as? NSNumber {
                result.insert(String(num.intValue))
            }
        }
        return result
    }

    @discardableResult
    private static func applyFrame(_ frame: CGRect, to window: AXUIElement) -> Bool {
        var origin = frame.origin
        var size = frame.size
        guard let posVal = AXValueCreate(.cgPoint, &origin),
              let sizeVal = AXValueCreate(.cgSize, &size)
        else { return false }
        let pos1 = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal) == .success
        let sizeOk = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeVal) == .success
        let pos2 = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posVal) == .success
        return (pos1 || pos2) && sizeOk
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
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

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? Bool
    }
}
