//
//  WorkspaceWindowInventory.swift
//  Spaceman
//
//  Captures normal application windows per space using CGWindowList + CGS
//  space lookup, without requiring Screen Recording permission.
//

import AppKit
import CoreGraphics

struct WorkspaceWindow: Equatable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let appName: String
    /// Normalized 0...1 coordinates in top-left display space.
    let normalizedFrame: CGRect
    /// Front-to-back ordering index (lower is closer to front).
    let zIndex: Int
}

struct WorkspaceAppSummary: Equatable {
    let ownerPID: pid_t
    let appName: String
    let windowCount: Int
}

struct WorkspaceSnapshot {
    let windowsBySpaceID: [String: [WorkspaceWindow]]
    let appIcons: [pid_t: NSImage]

    static let empty = WorkspaceSnapshot(windowsBySpaceID: [:], appIcons: [:])

    func windows(for spaceID: String) -> [WorkspaceWindow] {
        windowsBySpaceID[spaceID] ?? []
    }
}

enum WorkspaceWindowInventory {
    private static let minimumWindowDimension: CGFloat = 40
    private static let ignoredOwners: Set<String> = [
        "Window Server", "Dock", "Control Center", "Notification Center"
    ]

    /// Snapshot all normal windows mapped to their ManagedSpaceIDs.
    static func capture(spaces: [Space]) -> WorkspaceSnapshot {
        let regularSpaces = spaces.filter { !$0.isFullScreen }
        let knownSpaceIDs = Set(regularSpaces.map(\.spaceID))
        guard !knownSpaceIDs.isEmpty else { return .empty }

        let displayBoundsBySpace = displayBoundsMap(for: regularSpaces)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let rawList = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []

        let conn = _CGSDefaultConnection()
        var bySpace: [String: [WorkspaceWindow]] = [:]
        var icons: [pid_t: NSImage] = [:]
        var zIndex = 0

        for entry in rawList {
            guard let parsed = parseWindowEntry(entry, excludingPID: ownPID) else { continue }
            let spaceIDs = spaceIDsForWindow(parsed.windowID, connection: conn)
                .filter { knownSpaceIDs.contains($0) }
            guard shouldInclude(spaceIDs: spaceIDs, totalDesktopSpaces: knownSpaceIDs.count) else {
                continue
            }

            if icons[parsed.ownerPID] == nil,
               let icon = NSRunningApplication(processIdentifier: parsed.ownerPID)?.icon {
                icons[parsed.ownerPID] = icon
            }

            for spaceID in spaceIDs {
                let bounds = displayBoundsBySpace[spaceID] ?? CGDisplayBounds(CGMainDisplayID())
                let normalized = normalize(windowFrame: parsed.frame, in: bounds)
                guard normalized.width > 0.01, normalized.height > 0.01 else { continue }
                let window = WorkspaceWindow(
                    windowID: parsed.windowID,
                    ownerPID: parsed.ownerPID,
                    appName: parsed.appName,
                    normalizedFrame: normalized,
                    zIndex: zIndex)
                bySpace[spaceID, default: []].append(window)
            }
            zIndex += 1
        }

        return WorkspaceSnapshot(windowsBySpaceID: bySpace, appIcons: icons)
    }

    // MARK: - Pure helpers (unit-testable)

    /// Convert a global top-left window rect into clamped 0...1 display coordinates.
    static func normalize(windowFrame: CGRect, in displayBounds: CGRect) -> CGRect {
        guard displayBounds.width > 0, displayBounds.height > 0 else { return .zero }
        let minX = clamp((windowFrame.minX - displayBounds.minX) / displayBounds.width)
        let maxX = clamp((windowFrame.maxX - displayBounds.minX) / displayBounds.width)
        let minY = clamp((windowFrame.minY - displayBounds.minY) / displayBounds.height)
        let maxY = clamp((windowFrame.maxY - displayBounds.minY) / displayBounds.height)
        return CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
    }

    /// Skip sticky windows that appear on every desktop when multiple desktops exist.
    static func shouldInclude(spaceIDs: [String], totalDesktopSpaces: Int) -> Bool {
        guard !spaceIDs.isEmpty else { return false }
        if totalDesktopSpaces > 1 && spaceIDs.count >= totalDesktopSpaces {
            return false
        }
        return true
    }

    /// Deduplicate apps in front-to-back order, counting windows per app.
    static func distinctApps(for windows: [WorkspaceWindow]) -> [WorkspaceAppSummary] {
        var order: [pid_t] = []
        var names: [pid_t: String] = [:]
        var counts: [pid_t: Int] = [:]
        for window in windows.sorted(by: { $0.zIndex < $1.zIndex }) {
            if counts[window.ownerPID] == nil {
                order.append(window.ownerPID)
                names[window.ownerPID] = window.appName
            }
            counts[window.ownerPID, default: 0] += 1
        }
        return order.compactMap { pid in
            guard let name = names[pid], let count = counts[pid] else { return nil }
            return WorkspaceAppSummary(ownerPID: pid, appName: name, windowCount: count)
        }
    }

    /// Match a space against a search query using its name, number/label, or running app names.
    static func matches(query: String, space: Space, windows: [WorkspaceWindow]) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let title = displayTitle(for: space)
        if title.localizedCaseInsensitiveContains(trimmed) { return true }
        if String(space.spaceNumber).localizedCaseInsensitiveContains(trimmed) { return true }
        if space.spaceLabel.localizedCaseInsensitiveContains(trimmed) { return true }
        return windows.contains { $0.appName.localizedCaseInsensitiveContains(trimmed) }
    }

    static func displayTitle(for space: Space) -> String {
        let name = space.spaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "---" {
            return String(localized: "Desktop \(space.spaceNumber)")
        }
        return name
    }

    /// Resolve a Spaceman display identifier ("Main" or UUID string) to CGDirectDisplayID.
    static func cgDisplayID(for displayIdentifier: String) -> CGDirectDisplayID? {
        if displayIdentifier == "Main" { return CGMainDisplayID() }
        guard let uuid = CFUUIDCreateFromString(nil, displayIdentifier as CFString) else { return nil }
        let displayID = CGDisplayGetDisplayIDFromUUID(uuid)
        return displayID == 0 ? nil : displayID
    }

    // MARK: - Private helpers

    private struct RawWindow {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let appName: String
        let frame: CGRect
    }

    private static func parseWindowEntry(
        _ entry: [String: Any], excludingPID: pid_t
    ) -> RawWindow? {
        guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
              let alpha = entry[kCGWindowAlpha as String] as? Double, alpha > 0,
              let pidNum = entry[kCGWindowOwnerPID as String] as? NSNumber,
              let widNum = entry[kCGWindowNumber as String] as? NSNumber,
              let ownerName = entry[kCGWindowOwnerName as String] as? String,
              !ownerName.isEmpty, !ignoredOwners.contains(ownerName),
              let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: boundsDict)
        else { return nil }

        let pid = pid_t(pidNum.int32Value)
        guard pid != excludingPID,
              frame.width >= minimumWindowDimension,
              frame.height >= minimumWindowDimension
        else { return nil }

        return RawWindow(
            windowID: CGWindowID(widNum.uint32Value),
            ownerPID: pid,
            appName: ownerName,
            frame: frame)
    }

    private static func spaceIDsForWindow(_ windowID: CGWindowID, connection: Int32) -> [String] {
        let windows = [NSNumber(value: windowID)] as CFArray
        // kCGSAllSpacesMask (7) returns spaces across on-screen and off-screen desktops.
        guard let ids = CGSCopySpacesForWindows(connection, 7, windows)?
            .takeRetainedValue() as? [NSNumber]
        else { return [] }
        return ids.map(\.stringValue)
    }

    private static func displayBoundsMap(for spaces: [Space]) -> [String: CGRect] {
        var displayCache: [String: CGRect] = [:]
        var result: [String: CGRect] = [:]
        for space in spaces {
            if let cached = displayCache[space.displayID] {
                result[space.spaceID] = cached
            } else if let cgID = cgDisplayID(for: space.displayID) {
                let bounds = CGDisplayBounds(cgID)
                displayCache[space.displayID] = bounds
                result[space.spaceID] = bounds
            }
        }
        return result
    }

    private static func clamp(_ value: CGFloat) -> CGFloat {
        min(1, max(0, value))
    }
}
