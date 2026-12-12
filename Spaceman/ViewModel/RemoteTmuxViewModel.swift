//
//  RemoteTmuxViewModel.swift
//  Spaceman
//
//  View model for the Remote Tmux floating picker panel: manages SSH host selection,
//  async tmux session discovery, smart recent-only selection, stale session triage
//  (peek & kill), target Space/layout choices, and launching/tiling terminal windows.
//

import Cocoa
import Combine
import Foundation

final class RemoteTmuxViewModel: ObservableObject {

    enum FetchPhase: Equatable {
        case idle
        case loading(host: String)
        case loaded(host: String)
        case noSessions(host: String)
        case error(host: String, message: String)
    }

    enum SessionFilter: String, CaseIterable, Identifiable {
        case all
        case active
        case stale

        var id: String { rawValue }
    }

    private static let terminalKey = "remoteTmuxTerminal"
    private static let transportKey = "remoteTmuxTransport"
    private static let layoutKey = "remoteTmuxLayout"
    private static let renameSpaceKey = "remoteTmuxRenameSpace"
    private static let reuseWindowsKey = "remoteTmuxReuseWindows"
    private static let staleThresholdKey = "remoteTmuxStaleThresholdHours"
    private static let maxAutoSelectKey = "remoteTmuxMaxAutoSelect"
    private static let preferredDisplayKey = "remoteTmuxPreferredDisplayID"
    private static let hostPresetsKey = "remoteTmuxHostPresets"
    static let largeSelectionThreshold = 8

    @Published var hosts: [SSHHostEntry] = []
    @Published var hostInput: String = ""
    @Published var sessions: [TmuxSessionInfo] = []
    @Published var selectedSessionNames: Set<String> = []
    @Published var openSessionNames: Set<String> = []
    @Published var phase: FetchPhase = .idle
    @Published var sessionFilter: SessionFilter = .all

    @Published var expandedPreviewSession: String?
    @Published var panePreviews: [String: String] = [:]
    @Published var loadingPreviewSession: String?
    @Published var isClosingHostWindows: Bool = false

    private var isRestoringPreset = false

    @Published var selectedDisplayID: String {
        didSet {
            guard selectedDisplayID != oldValue else { return }
            defaults.set(selectedDisplayID, forKey: Self.preferredDisplayKey)
            syncSelectedSpaceToDisplay()
            refreshOpenSessions()
            if !isRestoringPreset { saveCurrentHostPreset() }
        }
    }
    @Published var selectedSpaceID: String {
        didSet {
            if !isRestoringPreset && selectedSpaceID != oldValue {
                saveCurrentHostPreset()
            }
        }
    }
    @Published var selectedTerminal: RemoteTerminalApp {
        didSet {
            defaults.set(selectedTerminal.rawValue, forKey: Self.terminalKey)
            refreshOpenSessions()
            if !isRestoringPreset { saveCurrentHostPreset() }
        }
    }
    @Published var selectedTransport: RemoteTransport {
        didSet {
            defaults.set(selectedTransport.rawValue, forKey: Self.transportKey)
            if !isRestoringPreset { saveCurrentHostPreset() }
        }
    }
    @Published var cachedHostETSupport: Bool?
    @Published var selectedLayout: RemoteTmuxLayout {
        didSet {
            defaults.set(selectedLayout.rawValue, forKey: Self.layoutKey)
            if !isRestoringPreset { saveCurrentHostPreset() }
        }
    }
    @Published var renameTargetSpace: Bool {
        didSet {
            defaults.set(renameTargetSpace, forKey: Self.renameSpaceKey)
            if !isRestoringPreset { saveCurrentHostPreset() }
        }
    }
    @Published var reuseExistingWindows: Bool {
        didSet { defaults.set(reuseExistingWindows, forKey: Self.reuseWindowsKey) }
    }
    @Published var staleThreshold: StaleThreshold {
        didSet {
            defaults.set(staleThreshold.rawValue, forKey: Self.staleThresholdKey)
            if !sessions.isEmpty {
                applyRecentSelection()
            }
        }
    }
    @Published var maxAutoSelect: SessionMaxAutoSelect {
        didSet {
            defaults.set(maxAutoSelect.rawValue, forKey: Self.maxAutoSelectKey)
            if !sessions.isEmpty {
                applyRecentSelection()
            }
        }
    }

    @Published var newSessionName: String = "main"
    @Published var isLaunching: Bool = false
    @Published var killingSessionNames: Set<String> = []
    @Published var launchStatus: String?
    @Published var launchError: String?
    @Published var isAccessibilityTrusted: Bool = AXIsProcessTrusted()

    let spaces: [Space]
    let displays: [RemoteDisplayOption]
    let availableTerminals: [RemoteTerminalApp]

    private let service: RemoteTmuxService
    private let launcher: RemoteTmuxLauncher
    private let defaults: UserDefaults
    private let nowProvider: () -> Date

    init(
        spaces: [Space],
        focusedDisplayID: String? = nil,
        screens: [ScreenDescriptor]? = nil,
        service: RemoteTmuxService = RemoteTmuxService(),
        launcher: RemoteTmuxLauncher = RemoteTmuxLauncher(),
        defaults: UserDefaults = .standard,
        initialHosts: [SSHHostEntry]? = nil,
        nowProvider: @escaping () -> Date = Date.init
    ) {
        let regularSpaces = spaces.filter { !$0.isFullScreen }
        self.spaces = regularSpaces
        self.service = service
        self.launcher = launcher
        self.defaults = defaults
        self.nowProvider = nowProvider
        self.availableTerminals = RemoteTerminalApp.availableApps

        let resolvedScreens = screens ?? RemoteTmuxDisplayResolver.currentScreens()
        let resolvedDisplays = RemoteTmuxDisplayResolver.resolveDisplays(
            from: regularSpaces, screens: resolvedScreens
        )
        self.displays = resolvedDisplays

        let savedDisplay = defaults.string(forKey: Self.preferredDisplayKey)
        let chosenDisplayID: String
        if let savedDisplay, resolvedDisplays.contains(where: { $0.displayID == savedDisplay }) {
            chosenDisplayID = savedDisplay
        } else if let focusedDisplayID,
                  resolvedDisplays.contains(where: { $0.displayID == focusedDisplayID }) {
            chosenDisplayID = focusedDisplayID
        } else {
            chosenDisplayID = resolvedDisplays.first?.displayID ?? ""
        }
        self.selectedDisplayID = chosenDisplayID

        let displaySpaces = regularSpaces.filter { $0.displayID == chosenDisplayID }
        let initialSpace = displaySpaces.first(where: \.isCurrentSpace)
            ?? displaySpaces.first
            ?? regularSpaces.first(where: \.isCurrentSpace)
            ?? regularSpaces.first
        self.selectedSpaceID = initialSpace?.spaceID ?? ""

        if let savedTerminal = defaults.string(forKey: Self.terminalKey),
           let parsed = RemoteTerminalApp(rawValue: savedTerminal),
           parsed.isInstalled {
            self.selectedTerminal = parsed
        } else {
            self.selectedTerminal = RemoteTerminalApp.preferredDefault()
        }

        if let savedTransport = defaults.string(forKey: Self.transportKey),
           let parsed = RemoteTransport(rawValue: savedTransport) {
            self.selectedTransport = parsed
        } else {
            self.selectedTransport = .auto
        }

        if let savedLayout = defaults.string(forKey: Self.layoutKey),
           let parsed = RemoteTmuxLayout(rawValue: savedLayout) {
            self.selectedLayout = parsed
        } else {
            self.selectedLayout = .autoGrid
        }

        if let savedThreshold = StaleThreshold(rawValue: defaults.integer(forKey: Self.staleThresholdKey)) {
            self.staleThreshold = savedThreshold
        } else {
            self.staleThreshold = .sevenDays
        }

        if defaults.object(forKey: Self.maxAutoSelectKey) != nil,
           let savedMax = SessionMaxAutoSelect(rawValue: defaults.integer(forKey: Self.maxAutoSelectKey)) {
            self.maxAutoSelect = savedMax
        } else {
            self.maxAutoSelect = .six
        }

        self.renameTargetSpace = defaults.bool(forKey: Self.renameSpaceKey)
        if defaults.object(forKey: Self.reuseWindowsKey) != nil {
            self.reuseExistingWindows = defaults.bool(forKey: Self.reuseWindowsKey)
        } else {
            self.reuseExistingWindows = true
        }

        let loadedHosts = initialHosts ?? RemoteTmuxService.loadAvailableHosts(defaults: defaults)
        self.hosts = loadedHosts
        if let mostRecent = loadedHosts.first(where: \.isRecent) {
            self.hostInput = mostRecent.alias
            self.restorePreset(for: mostRecent.alias)
            self.refreshCachedETSupport(for: mostRecent.alias)
        }
    }

    deinit {
        service.cancelFetch()
    }

    // MARK: - Computed Helpers

    var trimmedHost: String {
        hostInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var hasMultipleDisplays: Bool {
        displays.count > 1
    }

    var spacesOnSelectedDisplay: [Space] {
        guard !selectedDisplayID.isEmpty else { return spaces }
        let matching = spaces.filter { $0.displayID == selectedDisplayID }
        return matching.isEmpty ? spaces : matching
    }

    var targetSpace: Space? {
        spaces.first(where: { $0.spaceID == selectedSpaceID })
    }

    private func syncSelectedSpaceToDisplay() {
        let onDisplay = spacesOnSelectedDisplay
        if !onDisplay.contains(where: { $0.spaceID == selectedSpaceID }) {
            selectedSpaceID = (onDisplay.first(where: \.isCurrentSpace) ?? onDisplay.first)?.spaceID ?? ""
        }
    }

    func isStale(_ session: TmuxSessionInfo) -> Bool {
        session.isStale(now: nowProvider(), threshold: staleThreshold)
    }

    func relativeAge(for session: TmuxSessionInfo) -> String? {
        session.relativeActivityLabel(now: nowProvider())
    }

    var activeSessions: [TmuxSessionInfo] {
        sessions.filter { !isStale($0) }
    }

    var staleSessions: [TmuxSessionInfo] {
        sessions.filter { isStale($0) }
    }

    var visibleSessions: [TmuxSessionInfo] {
        switch sessionFilter {
        case .all:    return sessions
        case .active: return activeSessions
        case .stale:  return staleSessions
        }
    }

    var orderedSelectedSessions: [TmuxSessionInfo] {
        sessions.filter { selectedSessionNames.contains($0.name) }
    }

    var selectedStaleSessionNames: [String] {
        staleSessions.filter { selectedSessionNames.contains($0.name) }.map(\.name)
    }

    var selectedCount: Int {
        orderedSelectedSessions.count
    }

    var allVisibleSelected: Bool {
        let visible = visibleSessions
        return !visible.isEmpty && visible.allSatisfy { selectedSessionNames.contains($0.name) }
    }

    var largeSelectionWarning: String? {
        guard selectedCount > Self.largeSelectionThreshold else { return nil }
        return "\(selectedCount) sessions selected — tiles will be small"
    }

    /// Explains why only a subset was auto-selected when there are stale or overflow sessions.
    var smartSelectionNotice: String? {
        guard !sessions.isEmpty else { return nil }
        let staleCount = staleSessions.count
        let activeCount = activeSessions.count

        if activeCount == 0 && staleCount > 0 {
            return "All \(staleCount) sessions are older than \(staleThreshold.displayName)"
        }

        let capped = maxAutoSelect != .unlimited && activeCount > maxAutoSelect.rawValue
        if capped && staleCount > 0 {
            return "Showing \(activeCount) active (capped at \(maxAutoSelect.rawValue)) · \(staleCount) stale"
        }
        if capped {
            return "\(activeCount) active sessions · auto-selecting top \(maxAutoSelect.rawValue)"
        }
        if staleCount > 0 {
            return "\(activeCount) recently active · \(staleCount) stale (>\(staleThreshold.displayName))"
        }
        return nil
    }

    var filteredHosts: [SSHHostEntry] {
        let query = trimmedHost.lowercased()
        if query.isEmpty {
            return hosts
        }
        let matching = hosts.filter { entry in
            entry.alias.lowercased().contains(query)
                || (entry.hostName?.lowercased().contains(query) ?? false)
        }
        return matching.isEmpty ? hosts : matching
    }

    var canLaunchSelected: Bool {
        !isLaunching && killingSessionNames.isEmpty && !trimmedHost.isEmpty && selectedCount > 0
    }

    var primaryActionTitle: String {
        if isLaunching {
            return launchStatus ?? "Launching…"
        }
        let count = selectedCount
        if count == 0 {
            return "Open & Tile"
        }
        let reusedCount = reuseExistingWindows
            ? orderedSelectedSessions.filter { openSessionNames.contains($0.name) }.count
            : 0
        let newCount = count - reusedCount

        if newCount == 0 {
            return count == 1 ? "Focus Window" : "Re-tile \(count) Windows"
        }
        if reusedCount > 0 {
            return "Open \(newCount) & Tile \(count)"
        }
        return count == 1 ? "Open Session" : "Open & Tile \(count) Sessions"
    }

    func spaceLabel(for space: Space) -> String {
        let base: String
        if !space.spaceName.isEmpty {
            base = "\(space.spaceNumber) · \(space.spaceName)"
        } else {
            base = "Desktop \(space.spaceNumber)"
        }
        return space.isCurrentSpace ? "\(base) (Current)" : base
    }

    // MARK: - Selection Actions

    func applyFetchedSessions(_ fetched: [TmuxSessionInfo], host: String) {
        let sorted = RemoteTmuxSessionSelector.sortByRecentActivity(fetched)
        sessions = sorted
        selectedSessionNames = RemoteTmuxSessionSelector.defaultSelection(
            from: sorted,
            now: nowProvider(),
            staleThreshold: staleThreshold,
            maxAutoSelect: maxAutoSelect
        )
        // If every session is stale, jump straight to the Stale triage view.
        if !sorted.isEmpty && activeSessions.isEmpty {
            sessionFilter = .stale
        } else {
            sessionFilter = .all
        }
        refreshOpenSessions(for: host)
        phase = sorted.isEmpty ? .noSessions(host: host) : .loaded(host: host)
    }

    func applyRecentSelection() {
        selectedSessionNames = RemoteTmuxSessionSelector.defaultSelection(
            from: sessions,
            now: nowProvider(),
            staleThreshold: staleThreshold,
            maxAutoSelect: maxAutoSelect
        )
    }

    func toggleSession(_ name: String) {
        if selectedSessionNames.contains(name) {
            selectedSessionNames.remove(name)
        } else {
            selectedSessionNames.insert(name)
        }
    }

    func toggleSelectAllVisible() {
        let visibleNames = visibleSessions.map(\.name)
        if allVisibleSelected {
            for name in visibleNames {
                selectedSessionNames.remove(name)
            }
        } else {
            for name in visibleNames {
                selectedSessionNames.insert(name)
            }
        }
    }

    func selectAllSessions() {
        selectedSessionNames = Set(sessions.map(\.name))
    }

    func selectNoSessions() {
        selectedSessionNames.removeAll()
    }

    var isETInstalledLocally: Bool {
        RemoteTmuxService.etExecutablePath() != nil
    }

    var transportBadgeInfo: (label: String, isET: Bool, canRetryET: Bool)? {
        guard !trimmedHost.isEmpty else { return nil }
        switch selectedTransport {
        case .ssh:
            return ("ssh", false, false)
        case .et:
            return isETInstalledLocally
                ? ("et", true, false)
                : ("et not installed · ssh", false, false)
        case .auto:
            guard isETInstalledLocally else {
                return ("et not installed · ssh", false, false)
            }
            if let supported = cachedHostETSupport {
                return supported
                    ? ("et ready", true, false)
                    : ("ssh (et failed)", false, true)
            }
            return ("et → ssh", true, false)
        }
    }

    func refreshCachedETSupport(for hostOverride: String? = nil) {
        let host = hostOverride ?? trimmedHost
        cachedHostETSupport = RemoteTmuxService.cachedETSupport(for: host, defaults: defaults)
    }

    func retryETForCurrentHost() {
        let host = trimmedHost
        guard !host.isEmpty else { return }
        RemoteTmuxService.setCachedETSupport(nil, for: host, defaults: defaults)
        cachedHostETSupport = nil
        selectedTransport = .auto
    }

    // MARK: - Per-Host Presets

    static func loadHostPresets(defaults: UserDefaults = .standard) -> [String: RemoteHostPreset] {
        guard let data = defaults.data(forKey: hostPresetsKey),
              let decoded = try? JSONDecoder().decode([String: RemoteHostPreset].self, from: data)
        else { return [:] }
        return decoded
    }

    static func saveHostPreset(
        _ preset: RemoteHostPreset,
        for host: String,
        defaults: UserDefaults = .standard
    ) {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        var all = loadHostPresets(defaults: defaults)
        all[key] = preset
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: hostPresetsKey)
        }
    }

    func restorePreset(for host: String) {
        let key = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty,
              let preset = Self.loadHostPresets(defaults: defaults)[key]
        else { return }

        isRestoringPreset = true
        defer { isRestoringPreset = false }

        if let savedDisplay = preset.displayID,
           displays.contains(where: { $0.displayID == savedDisplay }) {
            selectedDisplayID = savedDisplay
            if let savedSpace = preset.spaceID,
               spacesOnSelectedDisplay.contains(where: { $0.spaceID == savedSpace }) {
                selectedSpaceID = savedSpace
            } else {
                syncSelectedSpaceToDisplay()
            }
        }
        if let layout = RemoteTmuxLayout(rawValue: preset.layoutRawValue) {
            selectedLayout = layout
        }
        renameTargetSpace = preset.renameSpace
        if let termRaw = preset.terminalRawValue,
           let term = RemoteTerminalApp(rawValue: termRaw),
           term.isInstalled {
            selectedTerminal = term
        }
        if let transportRaw = preset.transportRawValue,
           let transport = RemoteTransport(rawValue: transportRaw) {
            selectedTransport = transport
        }
    }

    func saveCurrentHostPreset() {
        let host = trimmedHost
        guard !host.isEmpty else { return }
        let preset = RemoteHostPreset(
            displayID: selectedDisplayID.isEmpty ? nil : selectedDisplayID,
            spaceID: selectedSpaceID.isEmpty ? nil : selectedSpaceID,
            layoutRawValue: selectedLayout.rawValue,
            renameSpace: renameTargetSpace,
            terminalRawValue: selectedTerminal.rawValue,
            transportRawValue: selectedTransport.rawValue
        )
        Self.saveHostPreset(preset, for: host, defaults: defaults)
    }

    // MARK: - Fetch, Peek, Capture, Close, Kill & Launch

    func selectHostAndFetch(_ alias: String) {
        hostInput = alias
        restorePreset(for: alias)
        refreshCachedETSupport(for: alias)
        fetchSessions()
    }

    func fetchSessions() {
        let host = trimmedHost
        guard !host.isEmpty else {
            phase = .error(host: "", message: RemoteTmuxServiceError.emptyHost.localizedDescription)
            return
        }

        restorePreset(for: host)
        refreshCachedETSupport(for: host)
        launchError = nil
        launchStatus = nil
        phase = .loading(host: host)
        sessions = []
        selectedSessionNames = []
        openSessionNames = []
        panePreviews = [:]
        expandedPreviewSession = nil
        loadingPreviewSession = nil
        sessionFilter = .all

        service.fetchSessions(host: host) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let fetched):
                self.applyFetchedSessions(fetched, host: host)
            case .failure(.cancelled):
                break
            case .failure(let error):
                self.phase = .error(host: host, message: error.localizedDescription)
            }
        }
    }

    func refreshAccessibilityTrust() {
        let trusted = AXIsProcessTrusted()
        if trusted != isAccessibilityTrusted {
            isAccessibilityTrusted = trusted
            if trusted {
                launchError = nil
                refreshOpenSessions()
            }
        }
    }

    func requestAccessibilityPermission() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [promptKey: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshOpenSessions(for hostOverride: String? = nil) {
        let host = hostOverride ?? trimmedHost
        guard !host.isEmpty else {
            openSessionNames = []
            return
        }
        openSessionNames = RemoteTmuxLauncher.findOpenTaggedSessions(
            host: host,
            terminal: selectedTerminal,
            onSpaceID: nil
        )
    }

    /// Toggle an inline captured-pane output preview for `session`.
    func togglePanePreview(for session: TmuxSessionInfo) {
        if expandedPreviewSession == session.name {
            expandedPreviewSession = nil
            return
        }
        expandedPreviewSession = session.name
        if panePreviews[session.name] != nil {
            return
        }
        refreshPanePreview(for: session)
    }

    func refreshPanePreview(for session: TmuxSessionInfo) {
        let host = trimmedHost
        guard !host.isEmpty else { return }
        loadingPreviewSession = session.name
        service.capturePanePreview(host: host, session: session.name) { [weak self] result in
            guard let self else { return }
            if self.loadingPreviewSession == session.name {
                self.loadingPreviewSession = nil
            }
            switch result {
            case .success(let preview):
                self.panePreviews[session.name] = preview
            case .failure(let error):
                self.panePreviews[session.name] = "Error: \(error.localizedDescription)"
            }
        }
    }

    /// Close all local terminal windows tagged `[host:*]` (remote tmux sessions stay alive).
    func closeAllOpenHostWindows() {
        let host = trimmedHost
        guard !host.isEmpty, !isClosingHostWindows else { return }
        isClosingHostWindows = true
        launchError = nil
        launcher.closeHostWindows(host: host, terminal: selectedTerminal) { [weak self] closed, error in
            guard let self else { return }
            self.isClosingHostWindows = false
            if let error {
                self.launchError = error
            } else {
                self.launchStatus = "Closed \(closed) window(s) for \(host)"
                self.refreshOpenSessions(for: host)
            }
        }
    }

    /// Open a single session in the terminal so the user can inspect it without closing the HUD.
    func peekSession(_ session: TmuxSessionInfo) {
        let host = trimmedHost
        guard !host.isEmpty else { return }
        launchError = nil
        launcher.openSingleSession(
            host: host,
            session: session.name,
            terminal: selectedTerminal,
            transport: selectedTransport
        ) { [weak self] error in
            guard let self else { return }
            self.refreshCachedETSupport(for: host)
            if let error {
                self.launchError = error
            } else {
                self.openSessionNames.insert(session.name)
            }
        }
    }

    /// Kill one or more remote tmux sessions over SSH and prune them from the live list.
    func killSessions(_ names: [String]) {
        let host = trimmedHost
        guard !host.isEmpty, !names.isEmpty else { return }

        launchError = nil
        for name in names {
            killingSessionNames.insert(name)
        }

        service.killSessions(host: host, sessionNames: names) { [weak self] result in
            guard let self else { return }
            for name in names {
                self.killingSessionNames.remove(name)
            }
            switch result {
            case .success(let killed):
                let killedSet = Set(killed.isEmpty ? names : killed)
                self.sessions.removeAll { killedSet.contains($0.name) }
                self.selectedSessionNames.subtract(killedSet)
                self.openSessionNames.subtract(killedSet)
                if self.sessions.isEmpty {
                    self.phase = .noSessions(host: host)
                } else if self.sessionFilter == .stale && self.staleSessions.isEmpty {
                    self.sessionFilter = .all
                }
            case .failure(let error):
                self.launchError = error.localizedDescription
            }
        }
    }

    func launchSelected(
        switchToSpace: @escaping (Space) -> Bool,
        renameSpace: @escaping (Space, String) -> Void,
        onComplete: @escaping (RemoteTmuxLaunchResult) -> Void
    ) {
        let names = orderedSelectedSessions.map(\.name)
        guard !names.isEmpty else { return }
        runLaunch(
            sessionNames: names,
            createIfMissing: false,
            switchToSpace: switchToSpace,
            renameSpace: renameSpace,
            onComplete: onComplete
        )
    }

    func createAndOpenSession(
        switchToSpace: @escaping (Space) -> Bool,
        renameSpace: @escaping (Space, String) -> Void,
        onComplete: @escaping (RemoteTmuxLaunchResult) -> Void
    ) {
        let cleaned = newSessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let session = cleaned.isEmpty ? "main" : cleaned
        runLaunch(
            sessionNames: [session],
            createIfMissing: true,
            switchToSpace: switchToSpace,
            renameSpace: renameSpace,
            onComplete: onComplete
        )
    }

    private func runLaunch(
        sessionNames: [String],
        createIfMissing: Bool,
        switchToSpace: @escaping (Space) -> Bool,
        renameSpace: @escaping (Space, String) -> Void,
        onComplete: @escaping (RemoteTmuxLaunchResult) -> Void
    ) {
        let host = trimmedHost
        guard !host.isEmpty, !sessionNames.isEmpty else { return }

        saveCurrentHostPreset()
        isLaunching = true
        launchError = nil
        launchStatus = "Preparing \(sessionNames.count) window(s)…"

        let request = RemoteTmuxLaunchRequest(
            host: host,
            sessionNames: sessionNames,
            createIfMissing: createIfMissing,
            terminal: selectedTerminal,
            transport: selectedTransport,
            layout: selectedLayout,
            targetSpace: targetSpace,
            renameTargetSpace: renameTargetSpace,
            reuseExistingWindows: reuseExistingWindows
        )

        launcher.launchAndTile(
            request: request,
            switchToSpace: switchToSpace,
            renameSpace: renameSpace,
            onStatus: { [weak self] status in
                self?.launchStatus = status
            },
            completion: { [weak self] result in
                guard let self else { return }
                self.isLaunching = false
                self.isAccessibilityTrusted = !result.accessibilityMissing
                self.launchStatus = result.summaryText
                if let errorMessage = result.errorMessage {
                    self.launchError = errorMessage
                } else if result.accessibilityMissing {
                    let targetName = self.displays.first(where: { $0.displayID == self.selectedDisplayID })?.name
                        ?? "the selected monitor"
                    self.launchError = "Opened \(result.openedCount) window(s), but Accessibility permission "
                        + "is required to move them to \(targetName) and tile them. Grant Accessibility below, "
                        + "then click again to tile."
                } else {
                    self.launchError = nil
                }
                self.hosts = RemoteTmuxService.loadAvailableHosts(defaults: self.defaults)
                self.refreshCachedETSupport(for: host)
                self.refreshOpenSessions(for: host)
                onComplete(result)
            }
        )
    }
}
