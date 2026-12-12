//
//  RemoteTmuxLauncher.swift
//  Spaceman
//
//  Launches remote SSH tmux sessions in Ghostty (with iTerm2 / Terminal.app fallbacks),
//  optionally reuses existing tagged windows, and tiles them across the target Space
//  using macOS Accessibility (AXUIElement).
//

import Cocoa
import os.log

struct RemoteTmuxLaunchRequest {
    let host: String
    let sessionNames: [String]
    let createIfMissing: Bool
    let terminal: RemoteTerminalApp
    let transport: RemoteTransport
    let layout: RemoteTmuxLayout
    let targetSpace: Space?
    let renameTargetSpace: Bool
    let reuseExistingWindows: Bool
}

struct RemoteTmuxLaunchResult {
    let openedCount: Int
    let reusedCount: Int
    let tiledCount: Int
    let resolvedTransport: ResolvedTransport
    let accessibilityMissing: Bool
    let errorMessage: String?

    var summaryText: String {
        if let errorMessage {
            return errorMessage
        }
        var parts: [String] = []
        if openedCount > 0 {
            parts.append("Opened \(openedCount) (\(resolvedTransport.displayName))")
        }
        if reusedCount > 0 {
            parts.append("reused \(reusedCount)")
        }
        if accessibilityMissing {
            parts.append("grant Accessibility to auto-tile")
        } else if tiledCount > 0 {
            parts.append("tiled \(tiledCount)")
        }
        return parts.isEmpty ? "Done" : parts.joined(separator: " · ")
    }
}

final class RemoteTmuxLauncher {
    private static let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "remoteTmuxLauncher")

    private struct TrackedAXWindow {
        let app: AXUIElement
        let window: AXUIElement
        let windowID: CGWindowID
        let title: String
        let spaceIDs: Set<String>
    }

    // MARK: - Open Session Detection

    /// Extract a session name from a window title tagged as `[host:session]`.
    static func extractSessionName(fromTitle title: String, host: String) -> String? {
        let prefix = "[\(host):"
        guard let startRange = title.range(of: prefix),
              let endRange = title.range(of: "]", range: startRange.upperBound..<title.endIndex)
        else { return nil }
        let session = String(title[startRange.upperBound..<endRange.lowerBound])
        return session.isEmpty ? nil : session
    }

    /// Return session names for `host` that currently have open tagged windows in `terminal`.
    static func findOpenTaggedSessions(
        host: String,
        terminal: RemoteTerminalApp,
        onSpaceID spaceID: String? = nil
    ) -> Set<String> {
        guard AXIsProcessTrusted() else { return [] }
        let windows = collectAXWindows(for: terminal)
        var openSessions: Set<String> = []
        for win in windows {
            if let spaceID, !win.spaceIDs.isEmpty, !win.spaceIDs.contains(spaceID) {
                continue
            }
            if let session = extractSessionName(fromTitle: win.title, host: host) {
                openSessions.insert(session)
            }
        }
        return openSessions
    }

    // MARK: - Close Host Windows

    /// Close all local terminal windows tagged with `[host:*]` using stable window IDs.
    /// Remote tmux sessions remain alive on the host.
    func closeHostWindows(
        host: String,
        terminal: RemoteTerminalApp,
        completion: @escaping (Int, String?) -> Void
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            DispatchQueue.main.async { completion(0, nil) }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let escapedPrefix = RemoteTmuxService.appleScriptEscape("[\(trimmedHost):")
            let script: String
            switch terminal {
            case .ghostty:
                // Collect stable window IDs first — closing while iterating `every window` throws -1719.
                script = """
                    tell application "Ghostty"
                        set targetIDs to {}
                        repeat with win in (every window)
                            if (name of win) contains "\(escapedPrefix)" then
                                set end of targetIDs to (id of win)
                            end if
                        end repeat
                        set closedCount to 0
                        repeat with wid in targetIDs
                            try
                                close window (first window whose id is wid)
                                set closedCount to closedCount + 1
                            end try
                        end repeat
                        return closedCount
                    end tell
                    """
            case .iterm2:
                script = """
                    tell application "iTerm2"
                        set targetIDs to {}
                        repeat with win in (every window)
                            if (name of win) contains "\(escapedPrefix)" then
                                set end of targetIDs to (id of win)
                            end if
                        end repeat
                        set closedCount to 0
                        repeat with wid in targetIDs
                            try
                                close (first window whose id is wid)
                                set closedCount to closedCount + 1
                            end try
                        end repeat
                        return closedCount
                    end tell
                    """
            case .terminal:
                script = """
                    tell application "Terminal"
                        set targetIDs to {}
                        repeat with win in (every window)
                            if (name of win) contains "\(escapedPrefix)" then
                                set end of targetIDs to (id of win)
                            end if
                        end repeat
                        set closedCount to 0
                        repeat with wid in targetIDs
                            try
                                close (first window whose id is wid)
                                set closedCount to closedCount + 1
                            end try
                        end repeat
                        return closedCount
                    end tell
                    """
            }

            var errorDict: NSDictionary?
            guard let appleScript = NSAppleScript(source: script) else {
                DispatchQueue.main.async { completion(0, "Could not compile close script.") }
                return
            }
            let result = appleScript.executeAndReturnError(&errorDict)
            if let errorDict {
                let brief = errorDict[NSAppleScript.errorBriefMessage] as? String
                DispatchQueue.main.async {
                    completion(0, brief ?? "Could not close \(terminal.displayName) windows.")
                }
            } else {
                let count = Int(result.int32Value)
                Self.log.notice(
                    "closeHostWindows host=\(trimmedHost, privacy: .public) closed=\(count, privacy: .public)"
                )
                DispatchQueue.main.async { completion(count, nil) }
            }
        }
    }

    // MARK: - Single Session Peek

    /// Open a single terminal window attached to `session` without rearranging existing windows.
    func openSingleSession(
        host: String,
        session: String,
        terminal: RemoteTerminalApp,
        transport: RemoteTransport = .auto,
        completion: @escaping (String?) -> Void
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !session.isEmpty else {
            DispatchQueue.main.async { completion("Missing host or session.") }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let etPath = RemoteTmuxService.etExecutablePath()
            let resolved = self.resolveLaunchTransport(
                preference: transport, host: trimmedHost, etPath: etPath, onStatus: { _ in }
            )
            let command = RemoteTmuxService.buildAttachCommand(
                host: trimmedHost,
                session: session,
                createIfMissing: false,
                transport: resolved,
                etPath: etPath,
                fallbackToSSH: transport == .auto && resolved == .et
            )
            let tag = RemoteTmuxService.windowTag(host: trimmedHost, session: session)
            let error = self.openTerminalWindow(terminal: terminal, command: command, windowTag: tag)
            DispatchQueue.main.async { completion(error) }
        }
    }

    private func resolveLaunchTransport(
        preference: RemoteTransport,
        host: String,
        etPath: String?,
        onStatus: @escaping (String) -> Void
    ) -> ResolvedTransport {
        let cached = RemoteTmuxService.cachedETSupport(for: host)
        return RemoteTmuxService.resolveTransport(
            preference: preference,
            etPath: etPath,
            cachedSupport: cached,
            probe: {
                DispatchQueue.main.async { onStatus("Checking et on \(host)…") }
                return RemoteTmuxService.probeETSupportSync(host: host, etPath: etPath)
            },
            recordResult: { supported in
                RemoteTmuxService.setCachedETSupport(supported, for: host)
            }
        )
    }

    // MARK: - Launch & Tile Workflow

    func launchAndTile(
        request: RemoteTmuxLaunchRequest,
        switchToSpace: @escaping (Space) -> Bool,
        renameSpace: @escaping (Space, String) -> Void,
        onStatus: @escaping (String) -> Void,
        completion: @escaping (RemoteTmuxLaunchResult) -> Void
    ) {
        let trimmedHost = request.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !request.sessionNames.isEmpty else {
            DispatchQueue.main.async {
                completion(RemoteTmuxLaunchResult(
                    openedCount: 0, reusedCount: 0, tiledCount: 0,
                    resolvedTransport: .ssh,
                    accessibilityMissing: false, errorMessage: "No sessions selected."
                ))
            }
            return
        }

        RemoteTmuxService.recordRecentHost(trimmedHost)

        if request.renameTargetSpace, let targetSpace = request.targetSpace {
            DispatchQueue.main.async {
                renameSpace(targetSpace, trimmedHost)
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            self.executeLaunchSequence(
                request: request,
                host: trimmedHost,
                switchToSpace: switchToSpace,
                onStatus: onStatus,
                completion: completion
            )
        }
    }

    private func executeLaunchSequence(
        request: RemoteTmuxLaunchRequest,
        host: String,
        switchToSpace: @escaping (Space) -> Bool,
        onStatus: @escaping (String) -> Void,
        completion: @escaping (RemoteTmuxLaunchResult) -> Void
    ) {
        // 1. Switch to target space if needed so newly created windows open on it.
        if let targetSpace = request.targetSpace, !targetSpace.isCurrentSpace {
            DispatchQueue.main.async { onStatus("Switching to space \(targetSpace.spaceNumber)…") }
            switchAndWaitForSpace(targetSpace, switchToSpace: switchToSpace)
        }

        let targetSpaceID = request.targetSpace?.spaceID
        let accessibilityTrusted = AXIsProcessTrusted()

        Self.log.notice(
            """
            start host=\(host, privacy: .public) sessions=\(request.sessionNames.count, privacy: .public) \
            targetSpace=\(targetSpaceID ?? "nil", privacy: .public) \
            targetDisplay=\(request.targetSpace?.displayID ?? "nil", privacy: .public) \
            axTrusted=\(accessibilityTrusted, privacy: .public)
            """
        )

        // 2. Inspect existing windows before launching so we can reuse matches & spot new windows.
        let preLaunchWindows = accessibilityTrusted ? Self.collectAXWindows(for: request.terminal) : []
        let preLaunchIDs = Set(preLaunchWindows.map(\.windowID))

        var reusableBySession: [String: TrackedAXWindow] = [:]
        if request.reuseExistingWindows && accessibilityTrusted {
            // Prefer windows already on the target space, then fall back to any open tagged window
            // (e.g. moving existing sessions onto a different monitor or retrying after AX grant).
            for win in preLaunchWindows {
                guard let session = Self.extractSessionName(fromTitle: win.title, host: host) else { continue }
                let onTarget = targetSpaceID == nil || win.spaceIDs.isEmpty
                    || win.spaceIDs.contains(targetSpaceID ?? "")
                if onTarget || reusableBySession[session] == nil {
                    reusableBySession[session] = win
                }
            }
        }

        // 3. Resolve transport (`et` by default with cached per-host fallback to `ssh`) only if opening new windows.
        let needsNewWindow = request.sessionNames.contains { reusableBySession[$0] == nil }
        let etPath = RemoteTmuxService.etExecutablePath()
        let resolvedTransport: ResolvedTransport
        if needsNewWindow {
            resolvedTransport = resolveLaunchTransport(
                preference: request.transport,
                host: host,
                etPath: etPath,
                onStatus: onStatus
            )
        } else {
            resolvedTransport = (request.transport == .ssh || etPath == nil) ? .ssh : .et
        }

        // 4. Open missing sessions in the selected terminal app.
        var openedCount = 0
        var reusedCount = 0
        var launchError: String?

        for session in request.sessionNames {
            if reusableBySession[session] != nil {
                reusedCount += 1
                continue
            }

            DispatchQueue.main.async {
                onStatus("Opening \(host):\(session) (\(resolvedTransport.displayName))…")
            }

            let command = RemoteTmuxService.buildAttachCommand(
                host: host,
                session: session,
                createIfMissing: request.createIfMissing,
                transport: resolvedTransport,
                etPath: etPath,
                fallbackToSSH: request.transport == .auto && resolvedTransport == .et
            )
            let tag = RemoteTmuxService.windowTag(host: host, session: session)

            if let error = openTerminalWindow(
                terminal: request.terminal,
                command: command,
                windowTag: tag
            ) {
                launchError = error
                Self.log.error(
                    "Failed opening \(host, privacy: .public):\(session, privacy: .public): \(error, privacy: .public)"
                )
            } else {
                openedCount += 1
                // Give the terminal a brief moment to register each window cleanly.
                Thread.sleep(forTimeInterval: 0.14)
            }
        }

        guard accessibilityTrusted else {
            Self.log.notice(
                "skipping tiling: AXIsProcessTrusted=false opened=\(openedCount, privacy: .public)"
            )
            let result = RemoteTmuxLaunchResult(
                openedCount: openedCount,
                reusedCount: reusedCount,
                tiledCount: 0,
                resolvedTransport: resolvedTransport,
                accessibilityMissing: true,
                errorMessage: openedCount == 0 && reusedCount == 0 ? launchError : nil
            )
            DispatchQueue.main.async { completion(result) }
            return
        }

        // 5. Wait for newly launched windows to appear and match them in requested session order.
        DispatchQueue.main.async { onStatus("Tiling \(request.sessionNames.count) windows…") }
        let matchedWindows = waitForWindows(
            host: host,
            sessions: request.sessionNames,
            terminal: request.terminal,
            targetSpaceID: targetSpaceID,
            preLaunchIDs: preLaunchIDs,
            reusableBySession: reusableBySession
        )

        // 6. Compute AX frames on the target display and tile all matched windows.
        let tiledCount = tileWindows(
            matchedWindows,
            layout: request.layout,
            targetSpace: request.targetSpace,
            terminal: request.terminal
        )

        let result = RemoteTmuxLaunchResult(
            openedCount: openedCount,
            reusedCount: reusedCount,
            tiledCount: tiledCount,
            resolvedTransport: resolvedTransport,
            accessibilityMissing: false,
            errorMessage: openedCount == 0 && reusedCount == 0 ? launchError : nil
        )
        Self.log.notice(
            """
            launch host=\(host, privacy: .public) transport=\(resolvedTransport.rawValue, privacy: .public) \
            opened=\(openedCount, privacy: .public) reused=\(reusedCount, privacy: .public) \
            matched=\(matchedWindows.count, privacy: .public) tiled=\(tiledCount, privacy: .public)
            """
        )
        DispatchQueue.main.async { completion(result) }
    }

    // MARK: - Space Switching

    private func switchAndWaitForSpace(
        _ targetSpace: Space,
        switchToSpace: @escaping (Space) -> Bool
    ) {
        let semaphore = DispatchSemaphore(value: 0)
        var observer: NSObjectProtocol?

        DispatchQueue.main.sync {
            observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { _ in
                semaphore.signal()
            }
            _ = switchToSpace(targetSpace)
        }

        _ = semaphore.wait(timeout: .now() + 0.75)

        if let observer {
            DispatchQueue.main.sync {
                NSWorkspace.shared.notificationCenter.removeObserver(observer)
            }
        }
        // Allow animation & window server focus to settle before creating windows.
        Thread.sleep(forTimeInterval: 0.20)
    }

    // MARK: - Terminal Launchers

    /// Returns nil on success, or an error string on failure.
    private func openTerminalWindow(
        terminal: RemoteTerminalApp,
        command: String,
        windowTag: String
    ) -> String? {
        switch terminal {
        case .ghostty:
            if openInGhosttyViaAppleScript(command: command, windowTag: windowTag) {
                return nil
            }
            return openInGhosttyViaOpenCommand(command: command, windowTag: windowTag)
        case .iterm2:
            return openInITerm2(command: command, windowTag: windowTag)
        case .terminal:
            return openInAppleTerminal(command: command, windowTag: windowTag)
        }
    }

    private func openInGhosttyViaAppleScript(command: String, windowTag: String) -> Bool {
        let escapedCmd = RemoteTmuxService.appleScriptEscape(command)
        let escapedTag = RemoteTmuxService.appleScriptEscape(windowTag)
        let script = """
            tell application "Ghostty"
                set cfg to new surface configuration
                set command of cfg to "\(escapedCmd)"
                set wait after command of cfg to true
                set newWin to new window with configuration cfg
                try
                    set name override of (selected tab of newWin) to "\(escapedTag)"
                    set name override of (focused terminal of selected tab of newWin) to "\(escapedTag)"
                end try
            end tell
            """
        var errorDict: NSDictionary?
        guard let appleScript = NSAppleScript(source: script) else { return false }
        appleScript.executeAndReturnError(&errorDict)
        if let errorDict {
            Self.log.info("Ghostty AppleScript fallback triggered: \(errorDict, privacy: .public)")
            return false
        }
        return true
    }

    private func openInGhosttyViaOpenCommand(command: String, windowTag: String) -> String? {
        guard let appPath = RemoteTerminalApp.ghostty.installedPath else {
            return "Ghostty.app is not installed."
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [
            "-na", appPath,
            "--args",
            "--title=\(windowTag)",
            "--wait-after-command=true",
            "-e", "/bin/sh", "-c", command
        ]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? nil : "Failed to launch Ghostty."
        } catch {
            return error.localizedDescription
        }
    }

    private func openInITerm2(command: String, windowTag: String) -> String? {
        let escapedCmd = RemoteTmuxService.appleScriptEscape(command)
        let escapedTag = RemoteTmuxService.appleScriptEscape(windowTag)
        let script = """
            tell application "iTerm2"
                activate
                set newWin to (create window with default profile command "\(escapedCmd)")
                try
                    tell current session of current tab of newWin
                        set name to "\(escapedTag)"
                    end tell
                end try
            end tell
            """
        return runAppleScript(script, appName: "iTerm2")
    }

    private func openInAppleTerminal(command: String, windowTag: String) -> String? {
        let escapedCmd = RemoteTmuxService.appleScriptEscape(command)
        let escapedTag = RemoteTmuxService.appleScriptEscape(windowTag)
        let script = """
            tell application "Terminal"
                activate
                do script "\(escapedCmd)"
                try
                    set custom title of front window to "\(escapedTag)"
                    set title displays custom title of front window to true
                end try
            end tell
            """
        return runAppleScript(script, appName: "Terminal")
    }

    private func runAppleScript(_ source: String, appName: String) -> String? {
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: source) else {
            return "Could not compile \(appName) launch script."
        }
        script.executeAndReturnError(&errorDict)
        if let errorDict {
            let brief = errorDict[NSAppleScript.errorBriefMessage] as? String
            return brief ?? "Failed to open \(appName) window (check Automation permission)."
        }
        return nil
    }

    // MARK: - Window Discovery & Tiling

    private func waitForWindows(
        host: String,
        sessions: [String],
        terminal: RemoteTerminalApp,
        targetSpaceID: String?,
        preLaunchIDs: Set<CGWindowID>,
        reusableBySession: [String: TrackedAXWindow]
    ) -> [TrackedAXWindow] {
        let deadline = Date().addingTimeInterval(3.5)
        var bestMatch: [TrackedAXWindow] = []

        while Date() < deadline {
            let allWindows = Self.collectAXWindows(for: terminal)
            let matched = matchWindows(
                allWindows: allWindows,
                host: host,
                sessions: sessions,
                targetSpaceID: targetSpaceID,
                preLaunchIDs: preLaunchIDs,
                reusableBySession: reusableBySession
            )
            if matched.count > bestMatch.count {
                bestMatch = matched
            }
            if matched.count >= sessions.count {
                return matched
            }
            Thread.sleep(forTimeInterval: 0.10)
        }
        return bestMatch
    }

    private func matchWindows(
        allWindows: [TrackedAXWindow],
        host: String,
        sessions: [String],
        targetSpaceID: String?,
        preLaunchIDs: Set<CGWindowID>,
        reusableBySession: [String: TrackedAXWindow]
    ) -> [TrackedAXWindow] {
        var usedIDs: Set<CGWindowID> = []
        var bySession: [String: TrackedAXWindow] = [:]

        // First match by exact `[host:session]` tag.
        // Newly created windows may initially spawn on whichever monitor had focus,
        // so always allow newly created windows to match across displays so we can move & tile them.
        for session in sessions {
            let tag = RemoteTmuxService.windowTag(host: host, session: session)
            if let exact = allWindows.first(where: { win in
                guard !usedIDs.contains(win.windowID), win.title.contains(tag) else { return false }
                let isNewWindow = !preLaunchIDs.contains(win.windowID)
                if isNewWindow { return true }
                return targetSpaceID == nil || win.spaceIDs.isEmpty || win.spaceIDs.contains(targetSpaceID ?? "")
            }) {
                bySession[session] = exact
                usedIDs.insert(exact.windowID)
            } else if let reused = reusableBySession[session], !usedIDs.contains(reused.windowID) {
                bySession[session] = reused
                usedIDs.insert(reused.windowID)
            }
        }

        // Fall back to newly created windows for any session whose title was overwritten by the shell.
        let unmatchedNewWindows = allWindows
            .filter { win in
                !preLaunchIDs.contains(win.windowID) && !usedIDs.contains(win.windowID)
            }
            .sorted { $0.windowID < $1.windowID }

        var fallbackIndex = 0
        var ordered: [TrackedAXWindow] = []
        for session in sessions {
            if let found = bySession[session] {
                ordered.append(found)
            } else if fallbackIndex < unmatchedNewWindows.count {
                let candidate = unmatchedNewWindows[fallbackIndex]
                fallbackIndex += 1
                usedIDs.insert(candidate.windowID)
                ordered.append(candidate)
            }
        }
        return ordered
    }

    private func tileWindows(
        _ windows: [TrackedAXWindow],
        layout: RemoteTmuxLayout,
        targetSpace: Space?,
        terminal: RemoteTerminalApp
    ) -> Int {
        guard !windows.isEmpty else { return 0 }

        var axBounds = CGRect.zero
        var resolvedScreenName = "unknown"
        DispatchQueue.main.sync {
            let screen = targetSpace.flatMap { Self.exactScreen(forDisplayID: $0.displayID) }
                ?? NSScreen.main
                ?? NSScreen.screens.first
            let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
                ?? NSScreen.screens.first?.frame.height
                ?? 0
            if let screen {
                resolvedScreenName = screen.localizedName
                axBounds = RemoteTmuxTileCalculator.axVisibleFrame(
                    visibleFrame: screen.visibleFrame,
                    primaryScreenHeight: primaryHeight
                )
            }
        }

        Self.log.notice(
            """
            tiling count=\(windows.count, privacy: .public) screen=\(resolvedScreenName, privacy: .public) \
            axBounds=(\(Int(axBounds.minX), privacy: .public),\(Int(axBounds.minY), privacy: .public),\
            \(Int(axBounds.width), privacy: .public)x\(Int(axBounds.height), privacy: .public))
            """
        )

        let frames = RemoteTmuxTileCalculator.computeFrames(
            count: windows.count,
            in: axBounds,
            layout: layout
        )
        guard frames.count == windows.count else { return 0 }

        var tiled = 0
        for (win, frame) in zip(windows, frames) {
            if Self.applyFrame(frame, to: win.window) {
                tiled += 1
            }
        }

        // Second pass after cross-monitor scaling and terminal character-cell snapping settle.
        Thread.sleep(forTimeInterval: 0.22)
        for (win, frame) in zip(windows, frames) {
            _ = Self.applyFrame(frame, to: win.window)
            AXUIElementPerformAction(win.window, kAXRaiseAction as CFString)
        }

        DispatchQueue.main.async {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: terminal.bundleIdentifier) {
                app.activate(options: [.activateIgnoringOtherApps])
            }
        }
        return tiled
    }

    private static func exactScreen(forDisplayID displayID: String) -> NSScreen? {
        guard let uuid = CFUUIDCreateFromString(kCFAllocatorDefault, displayID as CFString) else {
            return nil
        }
        let targetCGID = CGDisplayGetDisplayIDFromUUID(uuid)
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == targetCGID {
                return screen
            }
        }
        return nil
    }

    // MARK: - Accessibility Helpers

    private static func collectAXWindows(for terminal: RemoteTerminalApp) -> [TrackedAXWindow] {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: terminal.bundleIdentifier)
        var results: [TrackedAXWindow] = []

        for app in apps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let axWindows = windowsRef as? [AXUIElement]
            else { continue }

            for axWindow in axWindows {
                if let minimized = boolAttribute(axWindow, kAXMinimizedAttribute), minimized {
                    continue
                }
                if let subrole = stringAttribute(axWindow, kAXSubroleAttribute),
                   subrole != kAXStandardWindowSubrole as String {
                    continue
                }
                var windowID: CGWindowID = 0
                guard _AXUIElementGetWindow(axWindow, &windowID) == .success, windowID != 0 else {
                    continue
                }
                let title = stringAttribute(axWindow, kAXTitleAttribute) ?? ""
                let spaceIDs = spacesContaining(windowID: windowID)
                results.append(TrackedAXWindow(
                    app: axApp,
                    window: axWindow,
                    windowID: windowID,
                    title: title,
                    spaceIDs: spaceIDs
                ))
            }
        }
        return results
    }

    private static func spacesContaining(windowID: CGWindowID) -> Set<String> {
        let conn = _CGSDefaultConnection()
        let windowList = [NSNumber(value: windowID)] as CFArray
        guard let rawSpaces = CGSCopySpacesForWindows(conn, 0x7, windowList) as? [Any] else {
            return []
        }
        var result: Set<String> = []
        for item in rawSpaces {
            if let num = item as? NSNumber {
                result.insert(String(num.intValue))
            }
        }
        return result
    }

    @discardableResult
    private static func applyFrame(_ frame: CGRect, to window: AXUIElement) -> Bool {
        // Set position -> size -> position so macOS handles cross-screen & min-size constraints cleanly.
        let pos1 = setPosition(frame.origin, on: window)
        let sizeOk = setSize(frame.size, on: window)
        let pos2 = setPosition(frame.origin, on: window)
        return (pos1 || pos2) && sizeOk
    }

    private static func setPosition(_ origin: CGPoint, on window: AXUIElement) -> Bool {
        var mutable = origin
        guard let value = AXValueCreate(.cgPoint, &mutable) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
    }

    private static func setSize(_ size: CGSize, on window: AXUIElement) -> Bool {
        var mutable = size
        guard let value = AXValueCreate(.cgSize, &mutable) else { return false }
        return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }
}
