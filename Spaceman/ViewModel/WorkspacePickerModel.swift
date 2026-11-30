//
//  WorkspacePickerModel.swift
//  Spaceman
//
//  Pure state machine for the unified workspace preview & move overlay:
//  2D grid navigation, app/space filtering, mode toggling, and action resolution.
//

import Foundation

struct WorkspacePickerModel {
    enum Mode: Equatable {
        case browse
        case moveWindow
    }

    enum Action: Equatable {
        case switchTo(Space)
        case moveWindow(to: Space, behavior: WindowMover.MoveBehavior)
    }

    enum Direction {
        case left
        case right
        case up
        case down
        case next
        case previous
    }

    let spaces: [Space]
    let windowsBySpaceID: [String: [WorkspaceWindow]]
    let sourceSpaceID: String?
    let canMoveWindow: Bool
    let columns: Int

    private(set) var mode: Mode
    private(set) var query: String = ""
    private(set) var matches: [Space] = []
    private(set) var selectedIndex: Int = 0

    init(
        spaces: [Space],
        windowsBySpaceID: [String: [WorkspaceWindow]] = [:],
        sourceSpaceID: String? = nil,
        canMoveWindow: Bool = true,
        initialMode: Mode = .browse,
        columns: Int = 3
    ) {
        self.spaces = spaces
        self.windowsBySpaceID = windowsBySpaceID
        self.sourceSpaceID = sourceSpaceID
        self.canMoveWindow = canMoveWindow
        self.columns = max(1, columns)
        self.mode = initialMode
        self.matches = spaces
        self.selectedIndex = defaultSelectionIndex(in: spaces, mode: initialMode)
    }

    var isQueryEmpty: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func isSourceSpace(_ space: Space) -> Bool {
        if let sourceSpaceID {
            return space.spaceID == sourceSpaceID
        }
        return space.isCurrentSpace
    }

    mutating func setQuery(_ newQuery: String) {
        query = newQuery
        matches = spaces.filter { space in
            let windows = windowsBySpaceID[space.spaceID] ?? []
            return WorkspaceWindowInventory.matches(query: newQuery, space: space, windows: windows)
        }
        selectedIndex = defaultSelectionIndex(in: matches, mode: mode)
    }

    mutating func setMode(_ newMode: Mode) {
        guard mode != newMode else { return }
        mode = newMode
        if mode == .moveWindow,
           matches.indices.contains(selectedIndex),
           isSourceSpace(matches[selectedIndex]) {
            selectedIndex = defaultSelectionIndex(in: matches, mode: mode)
        }
    }

    mutating func toggleMode() {
        setMode(mode == .browse ? .moveWindow : .browse)
    }

    mutating func selectIndex(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        selectedIndex = index
    }

    mutating func moveSelection(_ direction: Direction) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        switch direction {
        case .left:
            selectedIndex = max(0, selectedIndex - 1)
        case .right:
            selectedIndex = min(count - 1, selectedIndex + 1)
        case .up:
            if selectedIndex >= columns {
                selectedIndex -= columns
            }
        case .down:
            let currentRow = selectedIndex / columns
            let lastRow = (count - 1) / columns
            if currentRow < lastRow {
                selectedIndex = min(count - 1, selectedIndex + columns)
            }
        case .next:
            selectedIndex = (selectedIndex + 1) % count
        case .previous:
            selectedIndex = (selectedIndex - 1 + count) % count
        }
    }

    /// Resolve the action triggered by Enter or clicking a tile at `index`.
    func resolveAction(at index: Int, shift: Bool, option: Bool) -> Action? {
        guard matches.indices.contains(index) else { return nil }
        let target = matches[index]
        switch mode {
        case .browse:
            if shift {
                guard canMoveWindow, !isSourceSpace(target) else { return nil }
                let behavior: WindowMover.MoveBehavior = option ? .follow : .stayOnCurrent
                return .moveWindow(to: target, behavior: behavior)
            }
            return .switchTo(target)
        case .moveWindow:
            guard canMoveWindow, !isSourceSpace(target) else { return nil }
            let behavior: WindowMover.MoveBehavior = (shift || option) ? .follow : .stayOnCurrent
            return .moveWindow(to: target, behavior: behavior)
        }
    }

    /// Quick-pick workspace `1`–`9` when the search field is empty.
    func resolveDigitPick(_ digit: Int, shift: Bool, option: Bool) -> Action? {
        guard isQueryEmpty, (1...9).contains(digit) else { return nil }
        let index = matches.firstIndex(where: { $0.spaceNumber == digit })
            ?? matches.firstIndex(where: { $0.spaceLabel == String(digit) })
        guard let index else { return nil }
        return resolveAction(at: index, shift: shift, option: option)
    }

    private func defaultSelectionIndex(in list: [Space], mode: Mode) -> Int {
        guard !list.isEmpty else { return 0 }
        switch mode {
        case .browse:
            if let currentIdx = list.firstIndex(where: { isSourceSpace($0) }) {
                return currentIdx
            }
            return 0
        case .moveWindow:
            if let movableIdx = list.firstIndex(where: { !isSourceSpace($0) }) {
                return movableIdx
            }
            return 0
        }
    }
}
