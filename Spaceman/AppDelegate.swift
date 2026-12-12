//
//  AppDelegate.swift
//  Spaceman
//
//  Created by Sasindu Jayasinghe on 23/11/20.
//

import SwiftUI
import KeyboardShortcuts
import OSLog

final class AppDelegate: NSObject, NSApplicationDelegate {

    @AppStorage("showHUD") private var showHUD = false
    @AppStorage("autoRefreshSpaces") private var autoRefreshSpaces = false
    @AppStorage("autoShrink") private var autoShrink = true
    @AppStorage("mainDisplayOnly") private var mainDisplayOnly = false
    private var workspaceHotkeysApplied: Bool?
    private let windowMover = WindowMover()
    private let windowTiler = WindowTiler()
    private let remoteTmuxService = RemoteTmuxService()
    private let remoteTmuxLauncher = RemoteTmuxLauncher()
    private lazy var registeredWorkspaceHotkeys = WorkspaceHotkeys { [weak self] action in
        self?.handleWorkspaceHotkey(action)
    }

    private var iconCreator: IconCreator!
    private var statusBar: StatusBar!
    private var spaceObserver: SpaceObserver!
    private var hudPanel = HUDPanel()
    private var missionControlLabels: MissionControlLabels!
    private var autoRefreshTimer: Timer?
    private(set) var currentSpaces: [Space] = []
    private var previousSpaceID: String?

    // Fit-to-width state
    private var fittedSize: IconSize?   // nil = the user's chosen size
    private var budget: CGFloat?        // measured room for the icon, nil = unknown
    private var lastIconWidth: CGFloat = 0
    private var lastSpaces: [Space] = []
    private var occlusionObserver: NSObjectProtocol?
    private var suppressOcclusionUntil: Date = .distantPast

    static var activeSpaceIDs: Set<String> = []
    static var activeSpaces: [Space] = []

    /// The running instance, for AppleScript commands. NSApp.delegate is the
    /// SwiftUI adaptor, so it cannot be cast to AppDelegate.
    private(set) static weak var shared: AppDelegate?

    func applicationDidFinishLaunching(_ aNotification: Notification) {
        AppDelegate.shared = self

        // Legacy settings migration - can be removed in future versions
        LegacyMigrations.perform()

        iconCreator = IconCreator()

        statusBar = StatusBar()
        statusBar.iconCreator = iconCreator

        spaceObserver = SpaceObserver()
        spaceObserver.delegate = self
        spaceObserver.updateSpaceInformation()

        missionControlLabels = MissionControlLabels()

        NSApp.activate(ignoringOtherApps: true)
        registerKeyboardShortcuts()

        // Listen for AppleScript "open preferences" notification
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openPreferencesFromScript),
            name: NSNotification.Name("OpenPreferences"),
            object: nil)

        // Re-register shortcuts after preferences are restored from backup
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePreferencesRestored),
            name: preferencesRestoredName,
            object: nil)

        // Fit-to-width: set up occlusion observer after a short delay
        // (the status bar window may not exist yet at launch)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            self.setupOcclusionObserver()
            self.shrinkIfEvicted()
        }

        // Auto-refresh timer — lives here so it survives the preferences window closing.
        if autoRefreshSpaces { startAutoRefreshTimer() }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(autoRefreshSettingChanged),
            name: UserDefaults.didChangeNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(workspaceHotkeysSettingChanged),
            name: UserDefaults.didChangeNotification,
            object: nil)
    }

    private func startAutoRefreshTimer() {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: 5, repeats: true) { _ in
            NotificationCenter.default.post(name: autoRefreshTriggeredName, object: nil)
        }
    }

    private func stopAutoRefreshTimer() {
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = nil
    }

    @objc private func workspaceHotkeysSettingChanged() {
        applyWorkspaceHotkeysSetting()
    }

    @objc private func autoRefreshSettingChanged() {
        if autoRefreshSpaces && autoRefreshTimer == nil {
            startAutoRefreshTimer()
        } else if !autoRefreshSpaces && autoRefreshTimer != nil {
            stopAutoRefreshTimer()
        }
    }

    func applicationWillTerminate(_ aNotification: Notification) {
        registeredWorkspaceHotkeys.stop()
    }

    // MARK: - Public Methods for Scripts/Shortcuts
    public func showPreferencesWindow() {
        statusBar.showPreferencesWindow(self)
    }

    @objc private func openPreferencesFromScript() {
        statusBar.showPreferencesWindow(self)
    }

    @objc private func handlePreferencesRestored() {
        registerKeyboardShortcuts()
    }

    private func registerKeyboardShortcuts() {
        KeyboardShortcuts.onKeyUp(for: .refresh) {
            postSettingsChanged()
        }
        KeyboardShortcuts.onKeyUp(for: .preferences) { [weak self] in
            guard let self = self else { return }
            self.statusBar.showPreferencesWindow(self)
        }
        KeyboardShortcuts.onKeyUp(for: .workspacePicker) { [weak self] in
            self?.presentWorkspacePicker(mode: .browse)
        }
        KeyboardShortcuts.onKeyUp(for: .moveWindowPicker) { [weak self] in
            self?.presentWorkspacePicker(mode: .moveWindow)
        }
        KeyboardShortcuts.onKeyUp(for: .quickRename) { [weak self] in
            self?.statusBar.showQuickRenamePanel()
        }
        KeyboardShortcuts.onKeyUp(for: .remoteTmux) { [weak self] in
            self?.statusBar.showRemoteTmuxPanel()
        }
        KeyboardShortcuts.onKeyUp(for: .tileMonitor) { [weak self] in
            self?.tileFocusedMonitor(layout: nil)
        }
        KeyboardShortcuts.onKeyUp(for: .zoomWindow) { [weak self] in
            self?.toggleZoomFocusedWindow()
        }
        KeyboardShortcuts.onKeyUp(for: .switchUp) { [weak self] in
            self?.statusBar.switchVertical(direction: -1)
        }
        KeyboardShortcuts.onKeyUp(for: .switchDown) { [weak self] in
            self?.statusBar.switchVertical(direction: 1)
        }
        KeyboardShortcuts.onKeyUp(for: .switchBack) { [weak self] in
            self?.switchToPreviousSpace()
        }
        applyWorkspaceHotkeysSetting()
    }

    // MARK: - Workspace hotkeys

    private func applyWorkspaceHotkeysSetting() {
        let enabled = UserDefaults.standard.bool(forKey: "workspaceHotkeys")
        guard enabled != workspaceHotkeysApplied else { return }
        workspaceHotkeysApplied = enabled
        if enabled {
            registeredWorkspaceHotkeys.start()
        } else {
            registeredWorkspaceHotkeys.stop()
        }
    }

    private func handleWorkspaceHotkey(_ action: WorkspaceHotkeys.Action) {
        switch action {
        case .cycleSpaces:
            cycleSpaces()
        case .switchToSpace(let number):
            switchToSpace(number: number)
        case .moveWindowToSpace(let number):
            moveFocusedWindow(toSpaceNumber: number)
        }
    }

    private func cycleSpaces() {
        let focusedDisplayID = SwitchOrchestrator.focusedDisplayID(from: currentSpaces)
        let activeSpaces = currentSpaces.filter { $0.isCurrentSpace }
        guard let current = activeSpaces.first(where: { $0.displayID == focusedDisplayID })
            ?? activeSpaces.first else { return }

        let desktops = currentSpaces.filter { $0.displayID == current.displayID && !$0.isFullScreen }
        guard !desktops.isEmpty else { return }
        let target = desktops.first(where: { $0.spaceNumber > current.spaceNumber }) ?? desktops[0]
        guard target.spaceID != current.spaceID else { return }
        statusBar.switchUsingGesture(to: target, from: current, spaces: currentSpaces)
    }

    /// Switch to a space by its global number, as shown in the menu bar.
    private func switchToSpace(number: Int) {
        guard let target = currentSpaces.first(where: { $0.spaceNumber == number }) else {
            statusBar.flashStatusBar()
            return
        }
        if target.isCurrentSpace { return }
        if !statusBar.switchToSpaceByID(target.spaceID, spaces: currentSpaces) {
            statusBar.flashStatusBar()
        }
    }

    private func presentWorkspacePicker(mode: WorkspacePickerModel.Mode) {
        statusBar.showWorkspacePicker(spaces: currentSpaces, mode: mode) { [weak self] window, target, behavior in
            self?.moveCapturedWindow(window, to: target, behavior: behavior)
        }
    }

    /// Move the focused window to a space by its global number, staying on the current space.
    private func moveFocusedWindow(toSpaceNumber number: Int) {
        let spaces = currentSpaces
        let captured = WindowMover.captureFocusedWindow(spaces: spaces)
        let sourceDisplayID = captured?.sourceDisplayID ?? SwitchOrchestrator.focusedDisplayID(from: spaces)
        let result = WindowMover.resolvePlan(
            number: number,
            spaces: spaces,
            sourceDisplayID: sourceDisplayID,
            sourceSpaceID: captured?.sourceSpaceID)
        executeMovePlanResult(result, captured: captured, behavior: .stayOnCurrent, spaces: spaces)
    }

    /// Move a window captured when the workspace picker opened.
    private func moveCapturedWindow(
        _ captured: WindowMover.MovableWindow,
        to target: Space,
        behavior: WindowMover.MoveBehavior
    ) {
        let spaces = currentSpaces
        let sourceDisplayID = captured.sourceDisplayID ?? SwitchOrchestrator.focusedDisplayID(from: spaces)
        let result = WindowMover.resolvePlan(
            target: target,
            sourceDisplayID: sourceDisplayID,
            sourceSpaceID: captured.sourceSpaceID)
        executeMovePlanResult(result, captured: captured, behavior: behavior, spaces: spaces)
    }

    private func executeMovePlanResult(
        _ result: Result<WindowMover.MovePlan, WindowMover.TargetError>,
        captured: WindowMover.MovableWindow?,
        behavior: WindowMover.MoveBehavior,
        spaces: [Space]
    ) {
        let plan: WindowMover.MovePlan
        switch result {
        case .success(let resolved):
            plan = resolved
        case .failure(.alreadyThere):
            return
        case .failure:
            statusBar.flashStatusBar()
            return
        }

        let target = plan.target
        let sourceSpace = captured.flatMap { win in spaces.first(where: { $0.spaceID == win.sourceSpaceID }) }
            ?? spaces.first(where: { $0.isCurrentSpace && $0.displayID == target.displayID })

        let callbacks = WindowMover.MoveCallbacks(
            switchToTarget: { [weak self] in
                // Only keyboard-shortcut switching carries a held window; gestures do not.
                self?.statusBar.switchToSpaceByID(target.spaceID, mode: .smooth, spaces: spaces) ?? false
            },
            returnToSource: { [weak self] in
                guard let self, let sourceSpace else { return }
                let liveSpaces = self.currentSpaces.isEmpty ? spaces : self.currentSpaces
                if sourceSpace.displayID == target.displayID {
                    var destination = liveSpaces.first(where: { $0.spaceID == sourceSpace.spaceID }) ?? sourceSpace
                    destination.isCurrentSpace = false
                    let fromSpace = liveSpaces.first(where: { $0.spaceID == target.spaceID }) ?? target
                    self.statusBar.switchUsingGesture(to: destination, from: fromSpace, spaces: liveSpaces)
                } else {
                    _ = self.statusBar.switchToSpaceByID(sourceSpace.spaceID, mode: .smooth, spaces: liveSpaces)
                }
            },
            onSuccess: { [weak self] sourceID, targetID in
                guard let self else { return }
                self.statusBar.workspacePreviews.invalidate(spaceIDs: [sourceID, targetID])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                    guard let self else { return }
                    self.statusBar.workspacePreviews.refreshCurrentSpaces(self.currentSpaces)
                }
            },
            onFailure: { [weak self] failure in
                guard let self else { return }
                if failure == .missingShortcut {
                    self.statusBar.showMissingShortcutBalloon(kind: .desktop)
                }
                self.statusBar.flashStatusBar()
            })

        windowMover.moveWindow(
            captured, plan: plan, behavior: behavior, spaces: spaces, callbacks: callbacks)
    }

    /// Switch to the space that was current before this one.
    /// Returns false when there is no previous space or it cannot be reached.
    @discardableResult
    func switchToPreviousSpace(mode: SwitchingMode? = nil) -> Bool {
        guard let targetSpaceID = previousSpaceID,
              let targetSpace = currentSpaces.first(where: { $0.spaceID == targetSpaceID }),
              !targetSpace.isCurrentSpace else {
            return false
        }
        return statusBar.switchToSpaceByID(targetSpaceID, mode: mode)
    }

    // MARK: - AppleScript Commands

    /// Switch to a space resolved from the complete (unfiltered) space list.
    func scriptSwitch(to space: Space, mode: SwitchingMode?) -> Bool {
        statusBar.switchToSpaceByID(space.spaceID, mode: mode, spaces: currentSpaces)
    }

    func scriptSwitchRelative(goRight: Bool, mode: SwitchingMode?) -> Bool {
        statusBar.switchRelative(goRight: goRight, mode: mode)
    }

    func scriptSwitchVertical(direction: Int, mode: SwitchingMode?) -> Bool {
        statusBar.switchVertical(direction: direction, mode: mode)
    }

    /// Move the focused window from AppleScript. Returns an error message on immediate failure.
    func scriptMoveWindow(to space: Space, follow: Bool) -> String? {
        let spaces = currentSpaces
        let captureResult = WindowMover.captureFocusedWindowResult(spaces: spaces)
        switch captureResult {
        case .accessibilityMissing:
            return String(localized: "Accessibility permission is required to move windows")
        case .fullScreen(let appName):
            return String(localized: "\(appName) is fullscreen and cannot be moved")
        case .noWindow:
            return String(localized: "No movable focused window found")
        case .captured(let captured):
            let sourceDisplayID = captured.sourceDisplayID
                ?? SwitchOrchestrator.focusedDisplayID(from: spaces)
            let result = WindowMover.resolvePlan(
                target: space,
                sourceDisplayID: sourceDisplayID,
                sourceSpaceID: captured.sourceSpaceID)
            if case .failure(let error) = result, error != .alreadyThere {
                return String(localized: "Target space cannot accept this window")
            }
            executeMovePlanResult(
                result, captured: captured,
                behavior: follow ? .follow : .stayOnCurrent, spaces: spaces)
            return nil
        }
    }

    // MARK: - Window Tiling & Remote Tmux Commands

    @discardableResult
    func tileFocusedMonitor(layout: RemoteTmuxLayout? = nil) -> Bool {
        windowTiler.tileFocusedMonitor(spaces: currentSpaces, explicitLayout: layout)
    }

    @discardableResult
    func toggleZoomFocusedWindow() -> Bool {
        windowTiler.toggleZoomFocusedWindow()
    }

    func scriptTileWindows(layout: RemoteTmuxLayout?) -> Bool {
        tileFocusedMonitor(layout: layout)
    }

    func scriptCloseRemoteTmux(
        host: String,
        completion: @escaping (Int, String?) -> Void
    ) {
        let terminal = resolvedTerminalForScript(host: host)
        remoteTmuxLauncher.closeHostWindows(host: host, terminal: terminal, completion: completion)
    }

    func scriptOpenRemoteTmux(
        host: String,
        displayArg: Any?,
        layout: RemoteTmuxLayout?,
        explicitSessions: [String]?,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        let spaces = currentSpaces.filter { !$0.isFullScreen }
        let displays = RemoteTmuxDisplayResolver.resolveDisplays(
            from: spaces, screens: RemoteTmuxDisplayResolver.currentScreens()
        )
        let preset = RemoteTmuxViewModel.loadHostPresets()[host]

        let targetDisplayID: String?
        if let num = displayArg as? NSNumber {
            let idx = num.intValue - 1
            guard idx >= 0, idx < displays.count else {
                completion(.failure(RemoteTmuxServiceError.sshFailed(
                    message: "Display \(num.intValue) not found (\(displays.count) connected)."
                )))
                return
            }
            targetDisplayID = displays[idx].displayID
        } else if let nameQuery = displayArg as? String {
            let trimmed = nameQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let matched = displays.first(where: {
                $0.name.localizedCaseInsensitiveContains(trimmed)
            }) else {
                let available = displays.map(\.name).joined(separator: ", ")
                completion(.failure(RemoteTmuxServiceError.sshFailed(
                    message: "Display matching \"\(trimmed)\" not found (available: \(available))."
                )))
                return
            }
            targetDisplayID = matched.displayID
        } else if let savedDisplay = preset?.displayID,
                  displays.contains(where: { $0.displayID == savedDisplay }) {
            targetDisplayID = savedDisplay
        } else {
            targetDisplayID = SwitchOrchestrator.focusedDisplayID(from: spaces) ?? displays.first?.displayID
        }

        let displaySpaces = targetDisplayID.map { did in spaces.filter { $0.displayID == did } } ?? spaces
        let targetSpace = displaySpaces.first(where: \.isCurrentSpace) ?? displaySpaces.first
        let chosenLayout = layout
            ?? preset.flatMap { RemoteTmuxLayout(rawValue: $0.layoutRawValue) }
            ?? .autoGrid
        let terminal = resolvedTerminalForScript(host: host)
        let transport = resolvedTransportForScript(host: host)
        let renameSpace = preset?.renameSpace ?? false

        let launch: ([String]) -> Void = { [weak self] sessionNames in
            guard let self else { return }
            guard !sessionNames.isEmpty else {
                completion(.failure(RemoteTmuxServiceError.sshFailed(
                    message: "No active tmux sessions found on \(host)."
                )))
                return
            }
            let request = RemoteTmuxLaunchRequest(
                host: host,
                sessionNames: sessionNames,
                createIfMissing: false,
                terminal: terminal,
                transport: transport,
                layout: chosenLayout,
                targetSpace: targetSpace,
                renameTargetSpace: renameSpace,
                reuseExistingWindows: true
            )
            self.remoteTmuxLauncher.launchAndTile(
                request: request,
                switchToSpace: { [weak self] space in
                    self?.statusBar.switchToTargetSpace(space) ?? false
                },
                renameSpace: { [weak self] space, name in
                    self?.statusBar.renameTargetSpace(space, to: name)
                },
                onStatus: { _ in },
                completion: { result in
                    if let errorMessage = result.errorMessage {
                        completion(.failure(RemoteTmuxServiceError.sshFailed(message: errorMessage)))
                    } else {
                        completion(.success(result.summaryText))
                    }
                }
            )
        }

        if let explicitSessions, !explicitSessions.isEmpty {
            launch(explicitSessions)
            return
        }

        remoteTmuxService.fetchSessions(host: host) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let fetched):
                let defaults = UserDefaults.standard
                let threshold = StaleThreshold(
                    rawValue: defaults.integer(forKey: "remoteTmuxStaleThresholdHours")
                ) ?? .sevenDays
                let maxSelect: SessionMaxAutoSelect
                if defaults.object(forKey: "remoteTmuxMaxAutoSelect") != nil,
                   let saved = SessionMaxAutoSelect(
                    rawValue: defaults.integer(forKey: "remoteTmuxMaxAutoSelect")
                   ) {
                    maxSelect = saved
                } else {
                    maxSelect = .six
                }
                let selectedSet = RemoteTmuxSessionSelector.defaultSelection(
                    from: fetched, staleThreshold: threshold, maxAutoSelect: maxSelect
                )
                let ordered = fetched.filter { selectedSet.contains($0.name) }.map(\.name)
                let fallback = fetched.prefix(maxSelect == .unlimited ? fetched.count : maxSelect.rawValue)
                    .map(\.name)
                launch(ordered.isEmpty ? Array(fallback) : ordered)
            }
        }
    }

    private func resolvedTerminalForScript(host: String) -> RemoteTerminalApp {
        if let raw = RemoteTmuxViewModel.loadHostPresets()[host]?.terminalRawValue,
           let app = RemoteTerminalApp(rawValue: raw), app.isInstalled {
            return app
        }
        if let raw = UserDefaults.standard.string(forKey: "remoteTmuxTerminal"),
           let app = RemoteTerminalApp(rawValue: raw), app.isInstalled {
            return app
        }
        return RemoteTerminalApp.preferredDefault()
    }

    private func resolvedTransportForScript(host: String) -> RemoteTransport {
        if let raw = RemoteTmuxViewModel.loadHostPresets()[host]?.transportRawValue,
           let transport = RemoteTransport(rawValue: raw) {
            return transport
        }
        if let raw = UserDefaults.standard.string(forKey: "remoteTmuxTransport"),
           let transport = RemoteTransport(rawValue: raw) {
            return transport
        }
        return .auto
    }

    // MARK: - AppleScript Properties

    func application(_ sender: NSApplication, delegateHandlesKey key: String) -> Bool {
        return key == "currentSpaceNumber" || key == "currentSpaceName"
            || key == "displayCount" || key == "currentDisplayNumber"
            || key == "spaceNames"
    }

    @objc var spaceNames: [String] {
        return currentSpaces.map { $0.spaceName }
    }

    @objc var currentSpaceNumber: Int {
        return currentSpaceOnFrontmostDisplay()?.spaceNumber ?? 0
    }

    @objc var currentSpaceName: String {
        return currentSpaceOnFrontmostDisplay()?.spaceName ?? ""
    }

    @objc var displayCount: Int {
        return orderedDisplayIDs().count
    }

    @objc var currentDisplayNumber: Int {
        let displayIDs = orderedDisplayIDs()
        guard let frontmostDisplayID = frontmostDisplayID() else { return 0 }
        if let index = displayIDs.firstIndex(of: frontmostDisplayID) {
            return index + 1
        }
        return 0
    }

    func orderedDisplayIDs() -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        // swiftlint:disable for_where
        // insert() mutates `seen` as a side effect; `where` can't do that
        for space in currentSpaces {
            if seen.insert(space.displayID).inserted {
                result.append(space.displayID)
            }
        }
        // swiftlint:enable for_where
        return result
    }

    private func frontmostDisplayID() -> String? {
        guard let mainScreen = NSScreen.main,
              let screenNumber = mainScreen.deviceDescription[
                  NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        else { return nil }
        let mainCGDisplayID = CGDirectDisplayID(screenNumber.uint32Value)
        for displayID in orderedDisplayIDs() {
            let uuid = CFUUIDCreateFromString(kCFAllocatorDefault, displayID as CFString)
            if CGDisplayGetDisplayIDFromUUID(uuid) == mainCGDisplayID {
                return displayID
            }
        }
        return nil
    }

    private func currentSpaceOnFrontmostDisplay() -> Space? {
        let activeSpaces = currentSpaces.filter { $0.isCurrentSpace }
        guard !activeSpaces.isEmpty else { return nil }
        if activeSpaces.count == 1 { return activeSpaces.first }

        if let displayID = frontmostDisplayID() {
            return activeSpaces.first { $0.displayID == displayID }
        }

        return activeSpaces.first
    }

    // MARK: - Fit-to-width
    //
    // The menu bar has a fixed amount of room to the left of the status item,
    // and macOS simply hides an item that does not fit. Fit-to-width measures
    // that room and renders the largest icon size that fits inside it, so the
    // space names are always shown in full. The text style, row layout and
    // names are never changed - only the size.
    //
    // The budget is the distance from the right edge of our own status item
    // to the left edge of the usable menu bar area (right of the notch on
    // notched Macs). Items to our right keep their positions when our item
    // changes width, so this measurement is stable.
    //
    // Occlusion is kept only as a backstop for the first render, before the
    // status item window exists and a measurement is possible.

    private static let fitLog = Logger(
        subsystem: Constants.AppInfo.bundleId, category: "fit")

    /// The user's chosen icon size, read fresh from UserDefaults because
    /// @AppStorage on an NSObject does not observe writes from Preferences.
    private var userIconSize: IconSize {
        guard let raw = UserDefaults.standard.object(forKey: "iconSize") as? Int,
              let size = IconSize(rawValue: raw) else { return .medium }
        return size
    }

    private var isTwoRowLayout: Bool {
        let raw = UserDefaults.standard.integer(forKey: "rowLayout")
        return (RowLayout(rawValue: raw) ?? .singleRow).isTwoRows
    }

    /// The widest the icon may be before macOS hides the status item: the gap
    /// between our item's right edge and the start of the usable menu bar.
    /// Returns nil while the item is hidden or not yet placed, because the
    /// window frame is only meaningful for a visible item.
    private func measureBudget() -> CGFloat? {
        guard let window = statusBar.statusBarWindow(),
              statusBar.isIconVisible() else { return nil }
        let screen = window.screen ?? NSScreen.main
        guard let screen = screen else { return nil }
        let leftBound = screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX
        let budget = window.frame.maxX - leftBound
        return budget > 0 ? budget : nil
    }

    /// Renders the status bar icon at the largest size that fits the budget.
    private func renderIcon(for spaces: [Space]) {
        // After setting a new image, macOS may briefly report the item as
        // occluded. Only the first-render backstop consults occlusion.
        suppressOcclusionUntil = Date().addingTimeInterval(1.0)

        // Filter to main display when enabled
        let displaySpaces: [Space]
        if mainDisplayOnly,
           let mainID = Self.mainDisplayID(from: spaces) {
            displaySpaces = spaces.filter { $0.displayID == mainID }
        } else {
            displaySpaces = spaces
        }

        if let measured = measureBudget() { budget = measured }

        let buttonAppearance = statusBar.getButtonAppearance()

        let size: IconSize
        let icon: NSImage
        if autoShrink {
            let fitted = Self.fitIcon(
                userSize: userIconSize, fittedSize: fittedSize,
                budget: budget, twoRows: isTwoRowLayout
            ) { candidateSize in
                self.iconCreator.getIcon(for: displaySpaces, appearance: buttonAppearance,
                                         sizeOverride: candidateSize)
            }
            if let budget = budget {
                Self.fitLog.log("""
                    fit: budget=\(Int(budget)) width=\(Int(fitted.icon.size.width)) \
                    size=\(fitted.size.rawValue) user=\(self.userIconSize.rawValue)
                    """)
            }
            fittedSize = fitted.size == userIconSize ? nil : fitted.size
            size = fitted.size
            icon = fitted.icon
        } else {
            // Auto-shrink disabled: always use the user's chosen size
            size = userIconSize
            icon = iconCreator.getIcon(for: displaySpaces, appearance: buttonAppearance,
                                        sizeOverride: size)
            fittedSize = nil
        }
        lastIconWidth = icon.size.width

        statusBar.updateStatusBar(withIcon: icon, withSpaces: displaySpaces)

        if occlusionObserver == nil {
            setupOcclusionObserver()
        }

        // Re-check once the item has been laid out: on the first render no
        // measurement was possible yet, and a measured budget can be too
        // generous if another item sits to our left.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            self?.shrinkIfEvicted()
        }
    }

    /// Observes the status bar window's occlusion state. When macOS hides the
    /// icon (e.g., not enough room), this triggers shrinkIfEvicted().
    private func setupOcclusionObserver() {
        guard occlusionObserver == nil,
              let window = statusBar.statusBarWindow() else { return }
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            self?.shrinkIfEvicted()
        }
    }

    /// Backstop: the item is hidden, so whatever we rendered was too wide.
    /// Tighten the budget below that width and re-render, which picks the
    /// largest size that fits underneath it. Never changes the text.
    private func shrinkIfEvicted() {
        guard autoShrink,
              !statusBar.isIconVisible(),
              Date() >= suppressOcclusionUntil else { return }

        switch Self.evictionResponse(
            budget: budget, lastIconWidth: lastIconWidth,
            fittedSize: fittedSize, userSize: userIconSize, twoRows: isTwoRowLayout) {
        case .stepDown(let smaller):
            fittedSize = smaller
            budget = nil
            Self.fitLog.log("evicted: stepping down to size=\(smaller.rawValue)")
        case .tightenBudget(let ceiling):
            budget = ceiling
            Self.fitLog.log("evicted: budget tightened to \(Int(ceiling))")
        case .giveUp:
            return
        }
        renderIcon(for: lastSpaces)
    }

    // MARK: - Fit-to-width decisions (pure, for testability)

    /// Renders the largest size that fits `budget`, stepping down from the start size.
    /// With a measured budget, start from the user's size every time so the icon
    /// grows back when room frees up. Without one, keep the size the occlusion
    /// backstop settled on and don't shrink further.
    static func fitIcon(
        userSize: IconSize, fittedSize: IconSize?, budget: CGFloat?, twoRows: Bool,
        render: (IconSize) -> NSImage
    ) -> (size: IconSize, icon: NSImage) {
        var currentSize = budget == nil ? (fittedSize ?? userSize) : userSize
        var currentIcon = render(currentSize)
        if let budget = budget {
            while currentIcon.size.width > budget,
                  let smaller = currentSize.nextSmaller(twoRows: twoRows) {
                currentSize = smaller
                currentIcon = render(currentSize)
            }
        }
        return (currentSize, currentIcon)
    }

    enum EvictionResponse: Equatable {
        /// Re-render under a budget just below the width that was hidden.
        case tightenBudget(CGFloat)
        /// Already budgeted below that width and still hidden: step the size
        /// down directly so we keep making progress.
        case stepDown(IconSize)
        /// Already at the smallest size; nothing more to try.
        case giveUp
    }

    /// Backstop decision when the item is hidden after rendering `lastIconWidth`.
    static func evictionResponse(
        budget: CGFloat?, lastIconWidth: CGFloat,
        fittedSize: IconSize?, userSize: IconSize, twoRows: Bool
    ) -> EvictionResponse {
        let ceiling = lastIconWidth - 1
        guard let current = budget, current <= ceiling else {
            return .tightenBudget(ceiling)
        }
        guard let smaller = (fittedSize ?? userSize).nextSmaller(twoRows: twoRows) else {
            return .giveUp
        }
        return .stepDown(smaller)
    }

    /// The display UUID of the main display (menu bar).
    private static func mainDisplayID(
        from spaces: [Space]
    ) -> String? {
        let mainCGID = CGMainDisplayID()
        let displayIDs = Set(spaces.map { $0.displayID })
        for displayID in displayIDs {
            guard let uuid = CFUUIDCreateFromString(
                kCFAllocatorDefault,
                displayID as CFString)
            else { continue }
            if CGDisplayGetDisplayIDFromUUID(uuid)
                == mainCGID {
                return displayID
            }
        }
        return nil
    }
}

extension AppDelegate: SpaceObserverDelegate {
    func didUpdateSpaces(spaces: [Space], trigger: SpaceUpdateTrigger) {
        // Track the previous active space - only when the space actually changes
        let oldCurrent = currentSpaces.first(where: { $0.isCurrentSpace })
        let newCurrent = spaces.first(where: { $0.isCurrentSpace })
        if let oldSpace = oldCurrent, let newSpace = newCurrent, oldSpace.spaceID != newSpace.spaceID {
            previousSpaceID = oldSpace.spaceID
        }

        currentSpaces = spaces
        statusBar.workspacePreviews.update(spaces: spaces, trigger: trigger)

        if let displayID = HUDPanel.targetDisplayID(
            spaces: spaces, previousSpaces: lastSpaces,
            trigger: trigger, showHUD: showHUD),
           let screen = HUDPanel.screen(forDisplayID: displayID) {
            let displaySpaces = spaces.filter { $0.displayID == displayID && !$0.isFullScreen }
            hudPanel.show(spaces: displaySpaces, on: screen)
        }

        statusBar.reloadShortcuts()
        lastSpaces = spaces

        // Re-measure the available room when the environment may have
        // changed, so the icon grows back if space freed up.
        if trigger.resetsFittedSize {
            fittedSize = nil
            budget = nil
        }

        renderIcon(for: spaces)

        AppDelegate.activeSpaceIDs = Set(spaces.map { $0.spaceID })
        AppDelegate.activeSpaces = spaces
        NotificationCenter.default.post(name: NSNotification.Name("ActiveSpacesChanged"), object: nil)
    }
}

@main
struct SpacemanApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    // Note:
    // - This is SwiftUI's SceneBuilder (var body: some Scene).
    // - Some toolchain combinations do not support runtime control flow (e.g., if/#available)
    //   inside the SceneBuilder closure, which may trigger:
    //   "closure containing control flow statement cannot be used with result builder 'SceneBuilder'".
    // - To maximize compatibility, return a single expression here and move availability checks
    //   into a regular function.
    var body: some Scene {
        makeSettingsScene()
    }

    // Note:
    // - Perform the #available(macOS 15) check in a regular function rather than inside
    //   the SceneBuilder closure to avoid result‑builder control‑flow limitations.
    // - Apply .defaultLaunchBehavior(.suppressed) only on macOS 15+.
    private func makeSettingsScene() -> some Scene {
        if #available(macOS 15.0, *) {
            return Settings {
                SettingsView()
            }
            .defaultLaunchBehavior(.suppressed)
        } else {
            return Settings {
                SettingsView()
            }
        }
    }
}

struct SettingsView: View {
    @StateObject private var tabState = PreferencesTabState()
    var body: some View {
        PreferencesView(tabState: tabState)
    }
}
