//
//  RemoteTmuxModels.swift
//  Spaceman
//
//  Data models, activity/stale selection logic, and pure tiling geometry for
//  launching and laying out remote SSH tmux sessions in terminal windows.
//

import Cocoa
import Foundation

// MARK: - Terminal App

enum RemoteTerminalApp: String, CaseIterable, Identifiable {
    case ghostty
    case iterm2
    case terminal

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ghostty:  return "Ghostty"
        case .iterm2:   return "iTerm2"
        case .terminal: return "Terminal"
        }
    }

    var bundleIdentifier: String {
        switch self {
        case .ghostty:  return "com.mitchellh.ghostty"
        case .iterm2:   return "com.googlecode.iterm2"
        case .terminal: return "com.apple.Terminal"
        }
    }

    var applicationPaths: [String] {
        switch self {
        case .ghostty:
            return [
                "/Applications/Ghostty.app",
                "\(NSHomeDirectory())/Applications/Ghostty.app"
            ]
        case .iterm2:
            return [
                "/Applications/iTerm.app",
                "\(NSHomeDirectory())/Applications/iTerm.app"
            ]
        case .terminal:
            return ["/System/Applications/Utilities/Terminal.app"]
        }
    }

    var installedPath: String? {
        let fileManager = FileManager.default
        if let found = applicationPaths.first(where: { fileManager.fileExists(atPath: $0) }) {
            return found
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) {
            return url.path
        }
        return nil
    }

    var isInstalled: Bool {
        installedPath != nil
    }

    static var availableApps: [RemoteTerminalApp] {
        let installed = allCases.filter(\.isInstalled)
        return installed.isEmpty ? [.terminal] : installed
    }

    static func preferredDefault() -> RemoteTerminalApp {
        if RemoteTerminalApp.ghostty.isInstalled { return .ghostty }
        if RemoteTerminalApp.iterm2.isInstalled { return .iterm2 }
        return .terminal
    }
}

// MARK: - Layout

enum RemoteTmuxLayout: String, CaseIterable, Identifiable {
    case autoGrid
    case columns
    case rows
    case masterStack

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .autoGrid:    return "Auto Grid"
        case .columns:     return "Columns"
        case .rows:        return "Rows"
        case .masterStack: return "Master + Stack"
        }
    }

    var symbolName: String {
        switch self {
        case .autoGrid:    return "square.grid.2x2"
        case .columns:     return "rectangle.split.3x1"
        case .rows:        return "rectangle.split.1x2"
        case .masterStack: return "sidebar.left"
        }
    }
}

// MARK: - Activity & Stale Thresholds

enum StaleThreshold: Int, CaseIterable, Identifiable {
    case oneDay = 24
    case threeDays = 72
    case sevenDays = 168
    case fourteenDays = 336
    case thirtyDays = 720

    var id: Int { rawValue }

    var seconds: TimeInterval {
        TimeInterval(rawValue) * 3600
    }

    var displayName: String {
        switch self {
        case .oneDay:       return "24 hours"
        case .threeDays:    return "3 days"
        case .sevenDays:    return "7 days"
        case .fourteenDays: return "14 days"
        case .thirtyDays:   return "30 days"
        }
    }
}

enum SessionMaxAutoSelect: Int, CaseIterable, Identifiable {
    case four = 4
    case six = 6
    case nine = 9
    case unlimited = 0

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .four:      return "Top 4"
        case .six:       return "Top 6"
        case .nine:      return "Top 9"
        case .unlimited: return "All active"
        }
    }
}

// MARK: - Transport (Eternal Terminal / SSH)

enum RemoteTransport: String, CaseIterable, Identifiable {
    case auto
    case et
    case ssh

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Auto (et → ssh)"
        case .et:   return "et"
        case .ssh:  return "ssh"
        }
    }

    var shortName: String {
        switch self {
        case .auto: return "Auto"
        case .et:   return "et"
        case .ssh:  return "ssh"
        }
    }
}

enum ResolvedTransport: String, Equatable {
    case et
    case ssh

    var displayName: String { rawValue }
}

// MARK: - Display Options

struct RemoteDisplayOption: Identifiable, Hashable {
    let displayID: String
    let name: String
    let isMain: Bool

    var id: String { displayID }
}

struct ScreenDescriptor {
    let displayID: String
    let localizedName: String
    let frame: CGRect
    let isMain: Bool
}

enum RemoteTmuxDisplayResolver {

    /// Build ordered, disambiguated display options for the monitors present in `spaces`.
    static func resolveDisplays(
        from spaces: [Space],
        screens: [ScreenDescriptor]
    ) -> [RemoteDisplayOption] {
        var orderedIDs: [String] = []
        var seen: Set<String> = []
        for space in spaces where !space.isFullScreen {
            if seen.insert(space.displayID).inserted {
                orderedIDs.append(space.displayID)
            }
        }

        let byID = Dictionary(uniqueKeysWithValues: screens.map { ($0.displayID, $0) })

        // Count duplicate localized names (e.g. two identical external monitors).
        var nameCounts: [String: Int] = [:]
        for displayID in orderedIDs {
            if let name = byID[displayID]?.localizedName {
                nameCounts[name, default: 0] += 1
            }
        }

        return orderedIDs.enumerated().map { idx, displayID in
            guard let desc = byID[displayID] else {
                return RemoteDisplayOption(
                    displayID: displayID,
                    name: "Display \(idx + 1)",
                    isMain: idx == 0
                )
            }
            let baseName = desc.localizedName.isEmpty ? "Display \(idx + 1)" : desc.localizedName
            let finalName: String
            if (nameCounts[baseName] ?? 0) > 1 {
                let sameName = orderedIDs.compactMap { byID[$0] }
                    .filter { $0.localizedName == baseName }
                    .sorted { $0.frame.minX < $1.frame.minX }
                if sameName.count == 2 {
                    let side = sameName[0].displayID == displayID ? "Left" : "Right"
                    finalName = "\(baseName) (\(side))"
                } else {
                    let pos = (sameName.firstIndex(where: { $0.displayID == displayID }) ?? idx) + 1
                    finalName = "\(baseName) (\(pos))"
                }
            } else {
                finalName = baseName
            }
            return RemoteDisplayOption(displayID: displayID, name: finalName, isMain: desc.isMain)
        }
    }

    /// Snapshot currently connected `NSScreen` descriptors mapped to CGS display UUIDs.
    static func currentScreens() -> [ScreenDescriptor] {
        let mainScreen = NSScreen.main
        return NSScreen.screens.compactMap { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let cgid = CGDirectDisplayID(num.uint32Value)
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(cgid)?.takeRetainedValue(),
                  let uuidString = CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
            else { return nil }
            return ScreenDescriptor(
                displayID: uuidString,
                localizedName: screen.localizedName,
                frame: screen.frame,
                isMain: screen == mainScreen
            )
        }
    }
}

// MARK: - SSH & Tmux Models

struct SSHHostEntry: Identifiable, Hashable {
    let alias: String
    let hostName: String?
    let user: String?
    let isRecent: Bool

    var id: String { alias }

    var subtitle: String? {
        switch (user, hostName) {
        case (let user?, let host?) where host != alias:
            return "\(user)@\(host)"
        case (nil, let host?) where host != alias:
            return host
        case (let user?, _):
            return "\(user)@\(alias)"
        default:
            return nil
        }
    }
}

struct RemoteHostPreset: Codable, Equatable {
    var displayID: String?
    var spaceID: String?
    var layoutRawValue: String
    var renameSpace: Bool
    var terminalRawValue: String?
    var transportRawValue: String?
}

struct TmuxSessionInfo: Identifiable, Hashable {
    private static let genericShells: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "login"
    ]

    let name: String
    let windowCount: Int
    let isAttached: Bool
    let createdTimestamp: TimeInterval?
    let lastActivityTimestamp: TimeInterval?
    var paneCommands: [String] = []
    var panePaths: [String] = []

    var id: String { name }

    var effectiveActivityTimestamp: TimeInterval? {
        lastActivityTimestamp ?? createdTimestamp
    }

    var windowCountLabel: String {
        windowCount == 1 ? "1 win" : "\(windowCount) wins"
    }

    /// Abbreviate remote paths like `/home/brandon/src/Spaceman` -> `~/src/Spaceman`
    /// and prefer concrete project folders over bare `~`.
    var primaryFolderSummary: String? {
        guard !panePaths.isEmpty else { return nil }
        var specific: [String] = []
        var homePaths: [String] = []
        var seen: Set<String> = []
        for rawPath in panePaths {
            let formatted = Self.shortenRemotePath(rawPath)
            guard !formatted.isEmpty, seen.insert(formatted).inserted else { continue }
            if formatted == "~" || formatted == "/" {
                homePaths.append(formatted)
            } else {
                specific.append(formatted)
            }
        }
        let ordered = specific + homePaths
        guard let first = ordered.first else { return nil }
        if ordered.count > 1 && specific.count > 1 {
            return "\(first) +\(specific.count - 1)"
        }
        return first
    }

    /// Shorten a POSIX path for compact display (e.g. `/home/alice/work/repo` -> `~/work/repo`).
    static func shortenRemotePath(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var normalized = trimmed
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }

        // Convert /home/<user>(/...) or /Users/<user>(/...) into ~(/...)
        let components = normalized.split(separator: "/", omittingEmptySubsequences: true)
        if components.count >= 2 && (components[0] == "home" || components[0] == "Users") {
            let rest = components.dropFirst(2)
            if rest.isEmpty {
                return "~"
            }
            if rest.count <= 2 {
                return "~/" + rest.joined(separator: "/")
            }
            return "…/" + rest.suffix(2).joined(separator: "/")
        }

        if components.count > 3 {
            return "…/" + components.suffix(2).joined(separator: "/")
        }
        return normalized
    }

    /// Prioritize interesting foreground commands ahead of idle shells.
    var paneCommandsSummary: String? {
        guard !paneCommands.isEmpty else { return nil }
        var interesting: [String] = []
        var shells: [String] = []
        var seen: Set<String> = []
        for rawCmd in paneCommands {
            let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cmd.isEmpty, seen.insert(cmd).inserted else { continue }
            let base = (cmd as NSString).lastPathComponent.lowercased()
            if Self.genericShells.contains(base) {
                shells.append(cmd)
            } else {
                interesting.append(cmd)
            }
        }
        let ordered = interesting + shells
        guard !ordered.isEmpty else { return nil }
        let preview = ordered.prefix(4)
        let suffix = ordered.count > 4 ? " +\(ordered.count - 4)" : ""
        return preview.joined(separator: " · ") + suffix
    }

    /// A session is stale if it is detached and has had no activity for at least `threshold`.
    func isStale(now: Date = Date(), threshold: StaleThreshold = .sevenDays) -> Bool {
        if isAttached { return false }
        guard let timestamp = effectiveActivityTimestamp else { return false }
        let age = now.timeIntervalSince1970 - timestamp
        return age >= threshold.seconds
    }

    /// Compact relative age string such as `"4m ago"`, `"2h ago"`, `"9d ago"`.
    func relativeActivityLabel(now: Date = Date()) -> String? {
        guard let timestamp = effectiveActivityTimestamp else { return nil }
        let seconds = max(0, now.timeIntervalSince1970 - timestamp)
        if seconds < 60 { return "just now" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = Int(seconds / 3600)
        if hours < 24 { return "\(hours)h ago" }
        let days = Int(seconds / 86_400)
        if days < 14 { return "\(days)d ago" }
        let weeks = days / 7
        if weeks < 9 { return "\(weeks)w ago" }
        let months = max(2, days / 30)
        return "\(months)mo ago"
    }
}

// MARK: - Activity Sorting & Smart Default Selection (Pure, Unit-Testable)

enum RemoteTmuxSessionSelector {

    /// Sort sessions most-recently-active first, breaking ties by attached status then name.
    static func sortByRecentActivity(_ sessions: [TmuxSessionInfo]) -> [TmuxSessionInfo] {
        sessions.sorted { lhs, rhs in
            let leftTS = lhs.effectiveActivityTimestamp ?? 0
            let rightTS = rhs.effectiveActivityTimestamp ?? 0
            if leftTS != rightTS { return leftTS > rightTS }
            if lhs.isAttached != rhs.isAttached { return lhs.isAttached }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Compute the default selection: only non-stale sessions, capped at `maxAutoSelect`.
    static func defaultSelection(
        from sortedSessions: [TmuxSessionInfo],
        now: Date = Date(),
        staleThreshold: StaleThreshold = .sevenDays,
        maxAutoSelect: SessionMaxAutoSelect = .six
    ) -> Set<String> {
        let active = sortedSessions.filter { !$0.isStale(now: now, threshold: staleThreshold) }
        guard !active.isEmpty else { return [] }
        if maxAutoSelect == .unlimited {
            return Set(active.map(\.name))
        }
        return Set(active.prefix(maxAutoSelect.rawValue).map(\.name))
    }
}

// MARK: - Tiling Calculator (Pure, Unit-Testable)

enum RemoteTmuxTileCalculator {

    /// Convert an AppKit `NSScreen.visibleFrame` (bottom-left origin relative to primary screen)
    /// into Accessibility / CoreGraphics coordinates (top-left origin relative to primary screen).
    static func axVisibleFrame(
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat
    ) -> CGRect {
        let axY = primaryScreenHeight - visibleFrame.maxY
        return CGRect(
            x: visibleFrame.minX,
            y: axY,
            width: visibleFrame.width,
            height: visibleFrame.height
        )
    }

    /// Compute non-overlapping AX window frames for `count` windows inside `bounds`.
    static func computeFrames(
        count: Int,
        in bounds: CGRect,
        layout: RemoteTmuxLayout,
        gap: CGFloat = 8,
        padding: CGFloat = 8
    ) -> [CGRect] {
        guard count > 0, bounds.width > 0, bounds.height > 0 else { return [] }

        let insetBounds = bounds.insetBy(dx: padding, dy: padding)
        let usable = (insetBounds.width > 100 && insetBounds.height > 100) ? insetBounds : bounds

        if count == 1 {
            return [roundedRect(usable)]
        }

        switch layout {
        case .autoGrid:
            return computeAutoGrid(count: count, in: usable, gap: gap)
        case .columns:
            return computeGridRows(rowCounts: [count], in: usable, gap: gap)
        case .rows:
            return computeGridRows(rowCounts: Array(repeating: 1, count: count), in: usable, gap: gap)
        case .masterStack:
            return computeMasterStack(count: count, in: usable, gap: gap)
        }
    }

    private static func computeAutoGrid(count: Int, in bounds: CGRect, gap: CGFloat) -> [CGRect] {
        let aspect = bounds.width / max(bounds.height, 1)

        // Two sessions: side-by-side on landscape screens, stacked on portrait screens.
        if count == 2 {
            let rowCounts = aspect >= 0.9 ? [2] : [1, 1]
            return computeGridRows(rowCounts: rowCounts, in: bounds, gap: gap)
        }

        // Three sessions: 3 columns on ultrawide, otherwise 2 on top + 1 full-width on bottom.
        if count == 3 && aspect >= 2.1 {
            return computeGridRows(rowCounts: [3], in: bounds, gap: gap)
        }

        let rowCount: Int
        if aspect < 0.85 {
            // Portrait display: prefer more rows than columns
            rowCount = Int(ceil(sqrt(Double(count) * 1.4)))
        } else {
            let idealCols = Int(ceil(sqrt(Double(count))))
            rowCount = Int(ceil(Double(count) / Double(idealCols)))
        }

        let clampedRows = max(1, min(count, rowCount))
        let basePerRow = count / clampedRows
        let extraRows = count % clampedRows
        var rowCounts: [Int] = []
        rowCounts.reserveCapacity(clampedRows)
        for rowIndex in 0..<clampedRows {
            rowCounts.append(basePerRow + (rowIndex < extraRows ? 1 : 0))
        }
        return computeGridRows(rowCounts: rowCounts, in: bounds, gap: gap)
    }

    private static func computeGridRows(rowCounts: [Int], in bounds: CGRect, gap: CGFloat) -> [CGRect] {
        let numRows = rowCounts.count
        guard numRows > 0 else { return [] }

        let totalGapY = gap * CGFloat(max(0, numRows - 1))
        let rowHeight = max(1, (bounds.height - totalGapY) / CGFloat(numRows))

        var frames: [CGRect] = []
        for (rowIndex, colsInRow) in rowCounts.enumerated() {
            guard colsInRow > 0 else { continue }
            let rowY = bounds.minY + CGFloat(rowIndex) * (rowHeight + gap)
            let isLastRow = rowIndex == numRows - 1
            let actualHeight = isLastRow ? (bounds.maxY - rowY) : rowHeight

            let totalGapX = gap * CGFloat(max(0, colsInRow - 1))
            let colWidth = max(1, (bounds.width - totalGapX) / CGFloat(colsInRow))

            for colIndex in 0..<colsInRow {
                let colX = bounds.minX + CGFloat(colIndex) * (colWidth + gap)
                let isLastCol = colIndex == colsInRow - 1
                let actualWidth = isLastCol ? (bounds.maxX - colX) : colWidth
                frames.append(roundedRect(CGRect(
                    x: colX,
                    y: rowY,
                    width: actualWidth,
                    height: actualHeight
                )))
            }
        }
        return frames
    }

    private static func computeMasterStack(count: Int, in bounds: CGRect, gap: CGFloat) -> [CGRect] {
        let masterRatio: CGFloat = 0.55
        let masterWidth = max(1, (bounds.width - gap) * masterRatio)
        let stackX = bounds.minX + masterWidth + gap
        let stackWidth = max(1, bounds.maxX - stackX)

        var frames: [CGRect] = [
            roundedRect(CGRect(
                x: bounds.minX,
                y: bounds.minY,
                width: masterWidth,
                height: bounds.height
            ))
        ]

        let stackCount = count - 1
        let stackBounds = CGRect(x: stackX, y: bounds.minY, width: stackWidth, height: bounds.height)
        frames.append(contentsOf: computeGridRows(
            rowCounts: Array(repeating: 1, count: stackCount),
            in: stackBounds,
            gap: gap
        ))
        return frames
    }

    private static func roundedRect(_ rect: CGRect) -> CGRect {
        CGRect(
            x: rect.origin.x.rounded(),
            y: rect.origin.y.rounded(),
            width: max(1, rect.size.width.rounded()),
            height: max(1, rect.size.height.rounded())
        )
    }
}
