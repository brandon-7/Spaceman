//
//  BulkRenameModel.swift
//  Spaceman
//
//  State and persistence logic for editing all workspace names and colors at once
//  (both row-by-row with keyboard navigation and via quick-list / presets).
//

import Cocoa
import Foundation

final class BulkRenameModel: ObservableObject {
    enum EditorMode: String, CaseIterable, Identifiable {
        case rows
        case quickList

        var id: String { rawValue }
    }

    struct ColorSwatch: Identifiable, Equatable {
        let id: String
        let name: String
        let hex: String
    }

    struct Preset: Identifiable, Equatable {
        let id: String
        let title: String
        let names: [String]
        let colorHexes: [String]
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let spaceNumber: Int
        let spaceLabel: String
        let displayIndex: Int
        let isCurrentSpace: Bool
        let isFullScreen: Bool
        let originalName: String
        var name: String
        let originalColorHex: String?
        var colorHex: String?
        let runningApps: [WorkspaceAppSummary]

        var sanitizedName: String {
            name.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var isModified: Bool {
            sanitizedName != originalName || colorHex != originalColorHex
        }

        var placeholder: String {
            if isFullScreen {
                return String(localized: "Full Screen")
            }
            return String(localized: "Desktop \(spaceLabel)")
        }
    }

    static let colorSwatches: [ColorSwatch] = [
        ColorSwatch(id: "blue", name: "Blue", hex: "3B82F6FF"),
        ColorSwatch(id: "indigo", name: "Indigo", hex: "6366F1FF"),
        ColorSwatch(id: "purple", name: "Purple", hex: "8B5CF6FF"),
        ColorSwatch(id: "pink", name: "Pink", hex: "EC4899FF"),
        ColorSwatch(id: "rose", name: "Red", hex: "EF4444FF"),
        ColorSwatch(id: "orange", name: "Orange", hex: "F97316FF"),
        ColorSwatch(id: "amber", name: "Amber", hex: "EAB308FF"),
        ColorSwatch(id: "emerald", name: "Green", hex: "10B981FF"),
        ColorSwatch(id: "teal", name: "Teal", hex: "14B8A6FF"),
        ColorSwatch(id: "slate", name: "Slate", hex: "64748BFF")
    ]

    static let presets: [Preset] = [
        Preset(
            id: "dev-agents-6",
            title: "Dev & Agents (Web, Dev, Agents, Comms, Ops, Scratch)",
            names: ["Web", "Dev", "Agents", "Comms", "Ops", "Scratch"],
            colorHexes: ["3B82F6FF", "10B981FF", "8B5CF6FF", "F97316FF", "EF4444FF", "64748BFF"]),
        Preset(
            id: "classic-6",
            title: "Classic 6 (Web, Dev, Comms, Agents, Ops, Personal)",
            names: ["Web", "Dev", "Comms", "Agents", "Ops", "Personal"],
            colorHexes: ["3B82F6FF", "10B981FF", "F97316FF", "8B5CF6FF", "EF4444FF", "14B8A6FF"]),
        Preset(
            id: "minimal-6",
            title: "Minimal (Main, Code, Chat, Docs, Media, Scratch)",
            names: ["Main", "Code", "Chat", "Docs", "Media", "Scratch"],
            colorHexes: ["3B82F6FF", "6366F1FF", "10B981FF", "EAB308FF", "EC4899FF", "64748BFF"])
    ]

    @Published var rows: [Row]
    @Published var mode: EditorMode = .rows
    @Published var quickListText: String = ""

    let initialFocusSpaceID: String?

    var hasMultipleDisplays: Bool {
        Set(rows.map(\.displayIndex)).count > 1
    }

    init(rows: [Row]) {
        self.rows = rows
        self.initialFocusSpaceID = rows.first(where: { $0.isCurrentSpace && !$0.isFullScreen })?.id
            ?? rows.first(where: { !$0.isFullScreen })?.id
            ?? rows.first?.id
        self.quickListText = Self.serializeQuickList(from: rows)
    }

    convenience init(
        spaces: [Space],
        inventory: WorkspaceSnapshot = .empty
    ) {
        let displayIndexByID = Self.displayIndexMap(for: spaces)
        let rows = spaces.map { space in
            let windows = inventory.windowsBySpaceID[space.spaceID] ?? []
            let apps = WorkspaceWindowInventory.distinctApps(for: windows)
            let cleaned = Self.editableName(for: space.spaceName)
            return Row(
                id: space.spaceID,
                spaceNumber: space.spaceNumber,
                spaceLabel: space.spaceLabel,
                displayIndex: displayIndexByID[space.displayID] ?? 1,
                isCurrentSpace: space.isCurrentSpace,
                isFullScreen: space.isFullScreen,
                originalName: cleaned,
                name: cleaned,
                originalColorHex: space.colorHex,
                colorHex: space.colorHex,
                runningApps: apps)
        }
        self.init(rows: rows)
    }

    var desktopRows: [Row] {
        rows.filter { !$0.isFullScreen }
    }

    var dirtyCount: Int {
        rows.filter(\.isModified).count
    }

    var hasChanges: Bool {
        dirtyCount > 0
    }

    var hasAnyColor: Bool {
        rows.contains(where: { $0.colorHex != nil })
    }

    var displayGroups: [(displayIndex: Int, rows: [Row])] {
        let grouped = Dictionary(grouping: rows, by: \.displayIndex)
        return grouped.keys.sorted().compactMap { index in
            guard let items = grouped[index], !items.isEmpty else { return nil }
            return (displayIndex: index, rows: items)
        }
    }

    // MARK: - Editing operations

    func setName(_ newValue: String, for spaceID: String) {
        guard let index = rows.firstIndex(where: { $0.id == spaceID }) else { return }
        let stripped = String(newValue.drop(while: { $0.isWhitespace }))
        rows[index].name = stripped
    }

    func setColorHex(_ hex: String?, for spaceID: String) {
        guard let index = rows.firstIndex(where: { $0.id == spaceID }) else { return }
        rows[index].colorHex = hex
    }

    func nextEditableSpaceID(after spaceID: String) -> String? {
        guard let currentIndex = rows.firstIndex(where: { $0.id == spaceID }) else { return nil }
        let nextIndex = currentIndex + 1
        return rows.indices.contains(nextIndex) ? rows[nextIndex].id : nil
    }

    func previousEditableSpaceID(before spaceID: String) -> String? {
        guard let currentIndex = rows.firstIndex(where: { $0.id == spaceID }) else { return nil }
        let prevIndex = currentIndex - 1
        return rows.indices.contains(prevIndex) ? rows[prevIndex].id : nil
    }

    func applyPreset(_ preset: Preset, includeColors: Bool) {
        let targets = rows.indices.filter { !rows[$0].isFullScreen }
        for (offset, rowIndex) in targets.enumerated() {
            if offset < preset.names.count {
                rows[rowIndex].name = preset.names[offset]
            }
            if includeColors, offset < preset.colorHexes.count {
                rows[rowIndex].colorHex = preset.colorHexes[offset]
            }
        }
        syncQuickListFromRows()
    }

    func clearAllNames() {
        for index in rows.indices where !rows[index].isFullScreen {
            rows[index].name = ""
        }
        syncQuickListFromRows()
    }

    func clearAllColors() {
        for index in rows.indices {
            rows[index].colorHex = nil
        }
    }

    func revertAll() {
        for index in rows.indices {
            rows[index].name = rows[index].originalName
            rows[index].colorHex = rows[index].originalColorHex
        }
        syncQuickListFromRows()
    }

    func switchMode(to newMode: EditorMode) {
        guard mode != newMode else { return }
        if newMode == .quickList {
            syncQuickListFromRows()
        } else {
            applyQuickListText(quickListText)
        }
        mode = newMode
    }

    func syncQuickListFromRows() {
        quickListText = Self.serializeQuickList(from: rows)
    }

    /// Parses either newline-separated or single-line comma-separated workspace names
    /// and applies them in order to non-fullscreen desktop rows.
    func applyQuickListText(_ text: String) {
        quickListText = text
        let parsed = Self.parseQuickList(text)
        let targets = rows.indices.filter { !rows[$0].isFullScreen }
        for (offset, rowIndex) in targets.enumerated() {
            if offset < parsed.count {
                rows[rowIndex].name = parsed[offset]
            }
        }
    }

    /// Preview mapping for the Quick List tab.
    func quickListPreview() -> [(spaceLabel: String, name: String)] {
        let parsed = Self.parseQuickList(quickListText)
        let desktops = desktopRows
        return desktops.enumerated().map { offset, row in
            let resolved = offset < parsed.count ? parsed[offset] : row.sanitizedName
            return (spaceLabel: row.spaceLabel, name: resolved)
        }
    }

    // MARK: - Persistence

    /// Atomically merges all edited rows into `SpaceNameStore` using `update()`,
    /// preserving disconnected display entries and stored positioning metadata.
    @discardableResult
    func commit(to nameStore: SpaceNameStore = .shared) -> Int {
        if mode == .quickList {
            applyQuickListText(quickListText)
        }
        let changed = rows.filter(\.isModified)
        guard !changed.isEmpty else { return 0 }

        nameStore.update { stored in
            for row in changed {
                let existing = stored[row.id] ?? SpaceNameInfo(
                    spaceNum: row.spaceNumber,
                    spaceName: row.originalName,
                    spaceLabel: row.spaceLabel,
                    currentDisplayIndex: row.displayIndex,
                    currentSpaceNumber: row.spaceNumber)
                stored[row.id] = existing
                    .withName(row.sanitizedName)
                    .withColor(row.colorHex)
            }
        }

        // Update baselines so repeated commits in inline mode reflect clean state.
        rows = rows.map { row in
            Row(
                id: row.id,
                spaceNumber: row.spaceNumber,
                spaceLabel: row.spaceLabel,
                displayIndex: row.displayIndex,
                isCurrentSpace: row.isCurrentSpace,
                isFullScreen: row.isFullScreen,
                originalName: row.sanitizedName,
                name: row.sanitizedName,
                originalColorHex: row.colorHex,
                colorHex: row.colorHex,
                runningApps: row.runningApps)
        }
        return changed.count
    }

    // MARK: - Pure helpers

    static func parseQuickList(_ raw: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let nonEmptyLines = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        // Single-line comma-separated convenience: "Web, Dev, Agents, Comms, Ops, Scratch"
        if nonEmptyLines.count == 1, let onlyLine = nonEmptyLines.first, onlyLine.contains(",") {
            return onlyLine
                .components(separatedBy: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }

        var result = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        while result.last?.isEmpty == true {
            result.removeLast()
        }
        return result
    }

    static func serializeQuickList(from rows: [Row]) -> String {
        rows.filter { !$0.isFullScreen }
            .map(\.sanitizedName)
            .joined(separator: "\n")
    }

    static func editableName(for rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "N/A" || trimmed == "---" {
            return ""
        }
        return trimmed
    }

    private static func displayIndexMap(for spaces: [Space]) -> [String: Int] {
        var map: [String: Int] = [:]
        var nextIndex = 1
        for space in spaces where map[space.displayID] == nil {
            map[space.displayID] = nextIndex
            nextIndex += 1
        }
        return map
    }
}
