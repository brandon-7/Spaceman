//
//  RemoteTmuxView.swift
//  Spaceman
//
//  Floating HUD picker for discovering remote SSH tmux sessions, auto-selecting
//  recently active sessions, triaging (peeking/killing) stale sessions, and
//  opening & tiling them onto a chosen Space.
//

import Cocoa
import SwiftUI

struct RemoteTmuxView: View {
    @ObservedObject var model: RemoteTmuxViewModel
    let switchToSpace: (Space) -> Bool
    let renameSpace: (Space, String) -> Void
    let onDismiss: () -> Void

    @FocusState private var hostFieldFocused: Bool
    @State private var pendingKillNames: [String] = []
    @State private var showKillConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            hostInputSection
            if !model.hosts.isEmpty {
                hostChipsRow
            }
            Divider()
            sessionBodySection
            Divider()
            layoutControlsSection
            if let warning = model.largeSelectionWarning {
                warningBanner(warning)
            }
            if let error = model.launchError {
                errorBanner(error)
            }
            footerBar
        }
        .padding(16)
        .frame(width: 590)
        .onAppear {
            model.refreshAccessibilityTrust()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                hostFieldFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshAccessibilityTrust()
        }
        .onChange(of: model.selectedSpaceID) { _ in
            model.refreshOpenSessions()
        }
        .alert(killAlertTitle, isPresented: $showKillConfirmation) {
            Button("Cancel", role: .cancel) {
                pendingKillNames = []
            }
            Button("Kill", role: .destructive) {
                let toKill = pendingKillNames
                pendingKillNames = []
                model.killSessions(toKill)
            }
        } message: {
            Text(killAlertMessage)
        }
    }

    private var killAlertTitle: String {
        if pendingKillNames.count == 1, let name = pendingKillNames.first {
            return "Kill tmux session \"\(name)\"?"
        }
        return "Kill \(pendingKillNames.count) stale tmux sessions?"
    }

    private var killAlertMessage: String {
        let list = pendingKillNames.prefix(6).joined(separator: ", ")
        let extra = pendingKillNames.count > 6 ? " (+\(pendingKillNames.count - 6) more)" : ""
        return "This runs `tmux kill-session` on \(model.trimmedHost) for: \(list)\(extra)."
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 18))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 1) {
                Text("Remote Tmux Sessions")
                    .font(.title3)
                    .fontWeight(.semibold)
                Text("SSH into a host, pick recent tmux sessions, or triage stale ones.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            Picker("", selection: $model.selectedTransport) {
                ForEach(RemoteTransport.allCases) { transport in
                    Text(transport.displayName).tag(transport)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 132)
            .help("Connection transport: defaults to Eternal Terminal (et) with cached SSH fallback")

            Picker("", selection: $model.selectedTerminal) {
                ForEach(model.availableTerminals) { app in
                    Text(app.displayName).tag(app)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 98)
            .help("Terminal app to open tmux sessions in")
        }
    }

    // MARK: - Host Input & Chips

    private var hostInputSection: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "network")
                    .foregroundColor(.secondary)
                    .font(.system(size: 12))
                TextField("SSH host (e.g. p26, a24, user@host)", text: $model.hostInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, design: .monospaced))
                    .focused($hostFieldFocused)
                    .onSubmit {
                        model.fetchSessions()
                    }
                if !model.hostInput.isEmpty {
                    Button {
                        model.hostInput = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                            .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(NSColor.textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color(NSColor.separatorColor), lineWidth: 1)
            )

            Button {
                model.fetchSessions()
            } label: {
                if case .loading = model.phase {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 56)
                } else {
                    Text("Fetch")
                        .frame(width: 56)
                }
            }
            .buttonStyle(.bordered)
            .disabled(model.trimmedHost.isEmpty || model.isLaunching)
        }
    }

    private var hostChipsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.filteredHosts.prefix(16)) { entry in
                    hostChip(entry)
                }
            }
            .padding(.vertical, 1)
        }
    }

    private func hostChip(_ entry: SSHHostEntry) -> some View {
        let isActive = model.trimmedHost == entry.alias
        return Button {
            model.selectHostAndFetch(entry.alias)
        } label: {
            HStack(spacing: 4) {
                if entry.isRecent {
                    Image(systemName: "clock")
                        .font(.system(size: 9))
                        .foregroundColor(isActive ? .accentColor : .secondary)
                }
                Text(entry.alias)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium, design: .monospaced))
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(isActive ? Color.accentColor.opacity(0.18) : Color(NSColor.controlBackgroundColor))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isActive ? Color.accentColor.opacity(0.65) : Color(NSColor.separatorColor).opacity(0.7),
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .help(entry.subtitle ?? entry.alias)
        .disabled(model.isLaunching)
    }

    // MARK: - Sessions Area

    @ViewBuilder
    private var sessionBodySection: some View {
        switch model.phase {
        case .idle:
            idleState
        case .loading(let host):
            loadingState(host: host)
        case .noSessions(let host):
            noSessionsState(host: host)
        case .error(let host, let message):
            errorState(host: host, message: message)
        case .loaded:
            loadedSessionsList
        }
    }

    private var idleState: some View {
        VStack(spacing: 6) {
            Image(systemName: "rectangle.3.group")
                .font(.system(size: 24))
                .foregroundColor(.secondary)
            Text("Select a host above or enter one and press Return")
                .font(.callout)
                .foregroundColor(.secondary)
            Text("Hosts are automatically loaded from ~/.ssh/config and recent connections.")
                .font(.caption)
                .foregroundColor(.secondary.opacity(0.85))
        }
        .frame(maxWidth: .infinity)
        .frame(height: 155)
    }

    private func loadingState(host: String) -> some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Querying tmux sessions on \(host)…")
                .font(.callout)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 155)
    }

    private func noSessionsState(host: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.system(size: 22))
                .foregroundColor(.secondary)
            Text("No active tmux sessions on \(host)")
                .font(.callout)
                .fontWeight(.medium)

            HStack(spacing: 8) {
                TextField("Session name", text: $model.newSessionName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 150)

                Button("Create & Open") {
                    model.createAndOpenSession(
                        switchToSpace: switchToSpace,
                        renameSpace: renameSpace
                    ) { result in
                        if result.errorMessage == nil {
                            onDismiss()
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isLaunching)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 155)
    }

    private func errorState(host: String, message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22))
                .foregroundColor(.orange)
            Text(host.isEmpty ? "Invalid host" : "Could not query \(host)")
                .font(.callout)
                .fontWeight(.medium)
            Text(message)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(4)
                .padding(.horizontal, 12)
            Button("Retry") {
                model.fetchSessions()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 155)
    }

    // MARK: - Loaded Sessions & Stale Triage

    private var loadedSessionsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            sessionFilterBar

            if let notice = model.smartSelectionNotice {
                smartSelectionBanner(notice)
            }

            if model.visibleSessions.isEmpty {
                emptyFilterState
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(model.visibleSessions) { session in
                            sessionRow(session)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 115, maxHeight: 245)
            }

            if model.sessionFilter == .stale && !model.staleSessions.isEmpty {
                staleTriageBar
            }
        }
    }

    private var sessionFilterBar: some View {
        HStack(spacing: 6) {
            filterPill(title: "All", count: model.sessions.count, filter: .all, tint: .accentColor)
            filterPill(title: "Active", count: model.activeSessions.count, filter: .active, tint: .green)
            filterPill(
                title: "Stale",
                count: model.staleSessions.count,
                filter: .stale,
                tint: .orange
            )

            Spacer()

            Button("Recent") {
                model.applyRecentSelection()
            }
            .buttonStyle(.link)
            .font(.caption)
            .help("Select up to \(model.maxAutoSelect.displayName.lowercased()) recently active sessions")

            Text("·")
                .font(.caption)
                .foregroundColor(.secondary)

            Button(model.allVisibleSelected ? "None" : "All") {
                model.toggleSelectAllVisible()
            }
            .buttonStyle(.link)
            .font(.caption)

            triageSettingsMenu
        }
    }

    private func filterPill(
        title: String,
        count: Int,
        filter: RemoteTmuxViewModel.SessionFilter,
        tint: Color
    ) -> some View {
        let isSelected = model.sessionFilter == filter
        return Button {
            model.sessionFilter = filter
        } label: {
            HStack(spacing: 4) {
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(isSelected ? tint : .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(isSelected ? tint.opacity(0.16) : Color(NSColor.controlBackgroundColor))
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? tint.opacity(0.55) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private var triageSettingsMenu: some View {
        Menu {
            Section("Auto-select cap") {
                ForEach(SessionMaxAutoSelect.allCases) { option in
                    Button {
                        model.maxAutoSelect = option
                    } label: {
                        if model.maxAutoSelect == option {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            }
            Section("Mark stale after") {
                ForEach(StaleThreshold.allCases) { option in
                    Button {
                        model.staleThreshold = option
                    } label: {
                        if model.staleThreshold == option {
                            Label(option.displayName, systemImage: "checkmark")
                        } else {
                            Text(option.displayName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 11.5))
                .foregroundColor(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Configure recent auto-select cap and stale threshold")
    }

    private func smartSelectionBanner(_ notice: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10.5))
                .foregroundColor(.secondary)
            Text(notice)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            if !model.staleSessions.isEmpty && model.sessionFilter != .stale {
                Button("Review Stale →") {
                    model.sessionFilter = .stale
                }
                .buttonStyle(.link)
                .font(.caption)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.7))
        )
    }

    private var emptyFilterState: some View {
        VStack(spacing: 6) {
            Text(model.sessionFilter == .stale
                 ? "No stale sessions (older than \(model.staleThreshold.displayName))"
                 : "No active sessions in the last \(model.staleThreshold.displayName)")
                .font(.callout)
                .foregroundColor(.secondary)
            Button("Show All Sessions") {
                model.sessionFilter = .all
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 115)
    }

    private var staleTriageBar: some View {
        let selectedStale = model.selectedStaleSessionNames
        return HStack(spacing: 8) {
            Image(systemName: "clock.badge.questionmark")
                .font(.system(size: 12))
                .foregroundColor(.orange)
            Text("Inspect a stale session with Peek, or kill unused ones.")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
            if !selectedStale.isEmpty {
                Button(role: .destructive) {
                    pendingKillNames = selectedStale
                    showKillConfirmation = true
                } label: {
                    Label("Kill \(selectedStale.count) Selected…", systemImage: "trash")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.killingSessionNames.isEmpty)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.orange.opacity(0.08))
        )
    }

    private func sessionRow(_ session: TmuxSessionInfo) -> some View {
        let isSelected = model.selectedSessionNames.contains(session.name)
        let isOpenLocally = model.openSessionNames.contains(session.name)
        let isStale = model.isStale(session)
        let isKilling = model.killingSessionNames.contains(session.name)
        let isExpanded = model.expandedPreviewSession == session.name

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    model.toggleSession(session.name)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                .font(.system(size: 14))
                                .foregroundColor(isSelected ? .accentColor : .secondary)

                            Text(session.name)
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundColor(isStale && !isSelected ? .secondary : .primary)
                                .lineLimit(1)

                            if isOpenLocally {
                                badgePill("Open", color: .green)
                            }

                            if isStale {
                                badgePill("Stale", color: .orange)
                            }

                            Spacer()

                            if let age = model.relativeAge(for: session) {
                                Text(age)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundColor(isStale ? .orange : .secondary)
                            }

                            Text(session.windowCountLabel)
                                .font(.system(size: 10.5))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color(NSColor.controlBackgroundColor)))

                            Text(session.isAttached ? "attached" : "detached")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(session.isAttached ? .blue : .secondary)
                                .frame(width: 52, alignment: .trailing)
                        }

                        if session.paneCommandsSummary != nil || session.primaryFolderSummary != nil {
                            HStack(spacing: 8) {
                                if let commands = session.paneCommandsSummary {
                                    HStack(spacing: 4) {
                                        Image(systemName: "chevron.right.square")
                                            .font(.system(size: 9.5))
                                            .foregroundColor(.secondary.opacity(0.8))
                                        Text(commands)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }
                                if let folder = session.primaryFolderSummary {
                                    HStack(spacing: 3) {
                                        Image(systemName: "folder")
                                            .font(.system(size: 9.5))
                                            .foregroundColor(.secondary.opacity(0.8))
                                        Text(folder)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundColor(.secondary.opacity(0.9))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                            }
                            .padding(.leading, 22)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                rowQuickActions(
                    session: session,
                    isStale: isStale,
                    isExpanded: isExpanded,
                    isKilling: isKilling
                )
            }

            if isExpanded {
                inlinePanePreviewBox(for: session)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(isSelected
                      ? Color.accentColor.opacity(0.08)
                      : Color(NSColor.controlBackgroundColor).opacity(isStale ? 0.35 : 0.5))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(
                    isSelected ? Color.accentColor.opacity(0.35) : Color.clear,
                    lineWidth: 1
                )
        )
    }

    private func rowQuickActions(
        session: TmuxSessionInfo,
        isStale: Bool,
        isExpanded: Bool,
        isKilling: Bool
    ) -> some View {
        HStack(spacing: 4) {
            Button {
                model.togglePanePreview(for: session)
            } label: {
                Image(systemName: isExpanded ? "eye.fill" : "eye")
                    .font(.system(size: 11.5))
                    .foregroundColor(isExpanded ? .accentColor : .secondary)
            }
            .buttonStyle(.borderless)
            .help("Preview recent terminal output from \"\(session.name)\"")
            .disabled(isKilling || model.isLaunching)

            if isStale || model.sessionFilter == .stale {
                Button {
                    model.peekSession(session)
                } label: {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .help("Peek: open \"\(session.name)\" in a terminal without closing this panel")
                .disabled(isKilling || model.isLaunching)

                if isKilling {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 16, height: 16)
                } else {
                    Button {
                        pendingKillNames = [session.name]
                        showKillConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11.5))
                            .foregroundColor(.red.opacity(0.85))
                    }
                    .buttonStyle(.borderless)
                    .help("Kill tmux session \"\(session.name)\" on \(model.trimmedHost)")
                    .disabled(model.isLaunching)
                }
            }
        }
    }

    private func inlinePanePreviewBox(for session: TmuxSessionInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Live pane output")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    model.refreshPanePreview(for: session)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10))
                }
                .buttonStyle(.borderless)
                .disabled(model.loadingPreviewSession == session.name)
            }

            if model.loadingPreviewSession == session.name && model.panePreviews[session.name] == nil {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Capturing pane…")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                .padding(.vertical, 6)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(model.panePreviews[session.name] ?? "")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundColor(Color(NSColor.labelColor))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 115)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.textBackgroundColor).opacity(0.9))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color(NSColor.separatorColor).opacity(0.7), lineWidth: 1)
        )
        .padding(.leading, 22)
    }

    private func badgePill(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    // MARK: - Layout & Target Space Controls

    private var layoutControlsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.hasMultipleDisplays {
                HStack(spacing: 6) {
                    Image(systemName: "display")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Text("Monitor:")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Picker("", selection: $model.selectedDisplayID) {
                        ForEach(model.displays) { display in
                            Text(display.name).tag(display.displayID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("Space:")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Picker("", selection: $model.selectedSpaceID) {
                        ForEach(model.spacesOnSelectedDisplay, id: \.spaceID) { space in
                            Text(model.spaceLabel(for: space)).tag(space.spaceID)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 220)
                }

                Spacer()

                HStack(spacing: 6) {
                    Text("Layout:")
                        .font(.callout)
                        .foregroundColor(.secondary)
                    Picker("", selection: $model.selectedLayout) {
                        ForEach(RemoteTmuxLayout.allCases) { layout in
                            Label(layout.displayName, systemImage: layout.symbolName)
                                .tag(layout)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 152)
                }
            }

            HStack(spacing: 16) {
                Toggle("Reuse open windows", isOn: $model.reuseExistingWindows)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                Toggle(
                    model.trimmedHost.isEmpty
                        ? "Rename Space to host"
                        : "Rename Space to \"\(model.trimmedHost)\"",
                    isOn: $model.renameTargetSpace
                )
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                if !model.openSessionNames.isEmpty && !model.trimmedHost.isEmpty {
                    Button {
                        model.closeAllOpenHostWindows()
                    } label: {
                        Label("Close \(model.openSessionNames.count) Open", systemImage: "xmark.square")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(
                        "Close local \(model.selectedTerminal.displayName) windows for \(model.trimmedHost) "
                            + "(remote tmux sessions stay alive)"
                    )
                    .disabled(model.isClosingHostWindows || model.isLaunching)
                }
            }
        }
    }

    private func warningBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text(message)
                .font(.caption)
                .foregroundColor(.orange)
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundColor(.red)
            Text(message)
                .font(.caption)
                .foregroundColor(.red)
                .lineLimit(2)
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if let status = model.launchStatus, model.isLaunching {
                ProgressView()
                    .controlSize(.small)
                Text(status)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            } else if !model.isAccessibilityTrusted {
                Button {
                    model.requestAccessibilityPermission()
                } label: {
                    Label("Grant Accessibility to move & tile…", systemImage: "lock.shield")
                        .font(.caption)
                }
                .buttonStyle(.link)
                .foregroundColor(.orange)
            } else if let badge = model.transportBadgeInfo {
                HStack(spacing: 6) {
                    badgePill(badge.label, color: badge.isET ? .green : .secondary)
                    if badge.canRetryET {
                        Button("Retry et") {
                            model.retryETForCurrentHost()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
            }

            Spacer()

            Button("Cancel") {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button(model.primaryActionTitle) {
                model.launchSelected(
                    switchToSpace: switchToSpace,
                    renameSpace: renameSpace
                ) { result in
                    if result.errorMessage == nil && !result.accessibilityMissing {
                        onDismiss()
                    }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canLaunchSelected)
        }
    }
}
