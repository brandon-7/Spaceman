//
//  RemoteTmuxService.swift
//  Spaceman
//
//  Parses ~/.ssh/config (including Include directives), persists recent hosts,
//  discovers remote tmux sessions over SSH, and builds shell-safe attach commands.
//

import Foundation
import os.log

enum RemoteTmuxServiceError: LocalizedError, Equatable {
    case emptyHost
    case tmuxNotInstalled(host: String)
    case sshFailed(message: String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .emptyHost:
            return "Enter an SSH host (for example: p26 or user@host)."
        case .tmuxNotInstalled(let host):
            return "tmux is not installed or not in PATH on \(host)."
        case .sshFailed(let message):
            return message
        case .cancelled:
            return "Cancelled."
        }
    }
}

final class RemoteTmuxService {
    private static let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "remoteTmux")
    private static let recentHostsKey = "remoteTmuxRecentHosts"
    private static let maxRecentHosts = 12

    private let lock = NSLock()
    private var activeProcess: Process?

    // MARK: - Window Tagging & Shell Commands

    /// Consistent window title tag used to identify and re-tile remote tmux windows.
    static func windowTag(host: String, session: String) -> String {
        "[\(host):\(session)]"
    }

    /// POSIX single-quote escaping safe for passing arbitrary host/session names to /bin/sh.
    static func shellQuote(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Escape a string for inclusion inside an AppleScript double-quoted string literal.
    static func appleScriptEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
    }

    /// Build the SSH command that attaches to (or creates) a remote tmux session.
    static func buildAttachCommand(
        host: String,
        session: String,
        createIfMissing: Bool = false
    ) -> String {
        let remotePath = "PATH=\"$PATH:/opt/homebrew/bin:/usr/local/bin\""
        let tmuxCommand: String
        if createIfMissing {
            tmuxCommand = "\(remotePath) tmux new-session -A -s \(shellQuote(session))"
        } else {
            // Prefixing with '=' forces tmux exact session-name matching.
            let exactTarget = "=\(session)"
            tmuxCommand = "\(remotePath) tmux attach-session -t \(shellQuote(exactTarget))"
        }
        return [
            "/usr/bin/ssh",
            "-t",
            "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=3",
            shellQuote(host),
            shellQuote(tmuxCommand)
        ].joined(separator: " ")
    }

    private static let fieldSeparator = "::|::"
    private static let panesSeparator = "---SPACEMAN_TMUX_PANES---"
    private static let killedPrefix = "KILLED:"

    /// Build arguments for `/usr/bin/ssh` to list tmux sessions and pane commands in one round trip.
    static func buildListSessionsArguments(host: String) -> [String] {
        let sep = fieldSeparator
        let sessionFormat = [
            "#{session_name}",
            "#{session_windows}",
            "#{session_attached}",
            "#{session_created}",
            "#{session_activity}"
        ].joined(separator: sep)
        let paneFormat = "#{session_name}\(sep)#{pane_current_command}\(sep)#{pane_current_path}"
        let pathExport = "PATH=\"$PATH:/opt/homebrew/bin:/usr/local/bin\""
        let remoteCmd = "\(pathExport) tmux list-sessions -F \(shellQuote(sessionFormat))"
            + " && printf '\\n\(panesSeparator)\\n'"
            + " && \(pathExport) tmux list-panes -a -F \(shellQuote(paneFormat))"
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=accept-new",
            host,
            remoteCmd
        ]
    }

    /// Build arguments for `/usr/bin/ssh` to kill one or more remote tmux sessions by exact name.
    static func buildKillSessionsArguments(host: String, sessionNames: [String]) -> [String] {
        let pathExport = "PATH=\"$PATH:/opt/homebrew/bin:/usr/local/bin\""
        let killCommands = sessionNames.map { name in
            let exactTarget = shellQuote("=\(name)")
            let marker = shellQuote("\(killedPrefix)\(name)")
            return "tmux kill-session -t \(exactTarget) && printf '%s\\n' \(marker)"
        }
        let remoteCmd = "\(pathExport); " + killCommands.joined(separator: "; ")
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "StrictHostKeyChecking=accept-new",
            host,
            remoteCmd
        ]
    }

    /// Build arguments for `/usr/bin/ssh` to capture the recent visible output of a session's active pane.
    static func buildCapturePaneArguments(host: String, session: String) -> [String] {
        let pathExport = "PATH=\"$PATH:/opt/homebrew/bin:/usr/local/bin\""
        // `capture-pane -t` expects a target-pane; trailing `:` targets the session's active pane.
        let exactPaneTarget = shellQuote("=\(session):")
        let remoteCmd = "\(pathExport) tmux capture-pane -p -t \(exactPaneTarget) -S -40"
        return [
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=6",
            "-o", "StrictHostKeyChecking=accept-new",
            host,
            remoteCmd
        ]
    }

    /// Trim blank trailing lines and return the last `maxLines` lines of captured pane output.
    static func trimPanePreview(_ rawOutput: String, maxLines: Int = 12) -> String {
        var lines = rawOutput.components(separatedBy: .newlines)
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeFirst()
        }
        guard !lines.isEmpty else { return "(empty pane)" }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    // MARK: - SSH Config & Recent Hosts

    /// Load recent hosts merged with aliases discovered in `~/.ssh/config`.
    static func loadAvailableHosts(
        sshConfigURL: URL = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".ssh/config"),
        defaults: UserDefaults = .standard
    ) -> [SSHHostEntry] {
        let recentAliases = loadRecentHosts(defaults: defaults)
        var visited: Set<String> = []
        let configHosts = loadSSHConfigHosts(from: sshConfigURL, visited: &visited)

        var byAlias: [String: SSHHostEntry] = [:]
        for entry in configHosts {
            byAlias[entry.alias] = entry
        }

        var merged: [SSHHostEntry] = []
        var seen: Set<String> = []

        // Put recently used hosts first, keeping metadata from ~/.ssh/config if available.
        for alias in recentAliases where seen.insert(alias).inserted {
            if let existing = byAlias[alias] {
                merged.append(SSHHostEntry(
                    alias: existing.alias,
                    hostName: existing.hostName,
                    user: existing.user,
                    isRecent: true
                ))
            } else {
                merged.append(SSHHostEntry(
                    alias: alias,
                    hostName: nil,
                    user: nil,
                    isRecent: true
                ))
            }
        }

        for entry in configHosts where seen.insert(entry.alias).inserted {
            merged.append(entry)
        }

        return merged
    }

    static func loadRecentHosts(defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: recentHostsKey) ?? []
    }

    static func recordRecentHost(_ host: String, defaults: UserDefaults = .standard) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var recent = loadRecentHosts(defaults: defaults).filter { $0 != trimmed }
        recent.insert(trimmed, at: 0)
        if recent.count > maxRecentHosts {
            recent = Array(recent.prefix(maxRecentHosts))
        }
        defaults.set(recent, forKey: recentHostsKey)
    }

    static func loadSSHConfigHosts(
        from fileURL: URL,
        visited: inout Set<String>
    ) -> [SSHHostEntry] {
        let standardized = fileURL.standardizedFileURL.path
        guard visited.insert(standardized).inserted,
              let content = try? String(contentsOf: fileURL, encoding: .utf8)
        else { return [] }

        let baseDir = fileURL.deletingLastPathComponent()
        return parseSSHConfig(content, baseDirectory: baseDir, visited: &visited)
    }

    /// Pure parser for OpenSSH config text. Follows `Include` directives when `baseDirectory` is given.
    static func parseSSHConfig(
        _ content: String,
        baseDirectory: URL? = nil,
        visited: inout Set<String>
    ) -> [SSHHostEntry] {
        var entries: [SSHHostEntry] = []
        var aliasToIndex: [String: Int] = [:]
        var currentBlockIndices: [Int] = []

        for rawLine in content.components(separatedBy: .newlines) {
            let line = stripSSHComment(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            guard let (keyword, value) = splitSSHDirective(line) else { continue }

            switch keyword.lowercased() {
            case "include":
                currentBlockIndices = []
                if let baseDirectory {
                    for pattern in tokenizeSSHValues(value) {
                        for includedURL in resolveIncludePattern(pattern, relativeTo: baseDirectory) {
                            let included = loadSSHConfigHosts(from: includedURL, visited: &visited)
                            for entry in included where aliasToIndex[entry.alias] == nil {
                                aliasToIndex[entry.alias] = entries.count
                                entries.append(entry)
                            }
                        }
                    }
                }

            case "match":
                currentBlockIndices = []

            case "host":
                currentBlockIndices = []
                for token in tokenizeSSHValues(value) {
                    guard isConcreteHostAlias(token) else { continue }
                    if let existingIndex = aliasToIndex[token] {
                        currentBlockIndices.append(existingIndex)
                    } else {
                        let newIndex = entries.count
                        entries.append(SSHHostEntry(
                            alias: token,
                            hostName: nil,
                            user: nil,
                            isRecent: false
                        ))
                        aliasToIndex[token] = newIndex
                        currentBlockIndices.append(newIndex)
                    }
                }

            case "hostname":
                let hostName = tokenizeSSHValues(value).first
                guard let hostName, !hostName.isEmpty else { continue }
                for idx in currentBlockIndices where entries[idx].hostName == nil {
                    let old = entries[idx]
                    entries[idx] = SSHHostEntry(
                        alias: old.alias,
                        hostName: hostName,
                        user: old.user,
                        isRecent: old.isRecent
                    )
                }

            case "user":
                let user = tokenizeSSHValues(value).first
                guard let user, !user.isEmpty else { continue }
                for idx in currentBlockIndices where entries[idx].user == nil {
                    let old = entries[idx]
                    entries[idx] = SSHHostEntry(
                        alias: old.alias,
                        hostName: old.hostName,
                        user: user,
                        isRecent: old.isRecent
                    )
                }

            default:
                continue
            }
        }

        return entries
    }

    private static func stripSSHComment(_ line: String) -> String {
        guard let hashIndex = line.firstIndex(of: "#") else { return line }
        return String(line[..<hashIndex])
    }

    private static func splitSSHDirective(_ line: String) -> (String, String)? {
        var idx = line.startIndex
        while idx < line.endIndex && !line[idx].isWhitespace && line[idx] != "=" {
            idx = line.index(after: idx)
        }
        guard idx > line.startIndex else { return nil }
        let keyword = String(line[..<idx])
        var remainder = String(line[idx...]).trimmingCharacters(in: .whitespaces)
        if remainder.hasPrefix("=") {
            remainder.removeFirst()
            remainder = remainder.trimmingCharacters(in: .whitespaces)
        }
        guard !remainder.isEmpty else { return nil }
        return (keyword, remainder)
    }

    private static func tokenizeSSHValues(_ value: String) -> [String] {
        value.split(whereSeparator: { $0.isWhitespace })
            .map { token in
                var str = String(token)
                if str.count >= 2 && str.hasPrefix("\"") && str.hasSuffix("\"") {
                    str.removeFirst()
                    str.removeLast()
                }
                return str
            }
            .filter { !$0.isEmpty }
    }

    private static func isConcreteHostAlias(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        if token.hasPrefix("!") { return false }
        if token.contains("*") || token.contains("?") { return false }
        return true
    }

    private static func resolveIncludePattern(_ pattern: String, relativeTo baseDirectory: URL) -> [URL] {
        let expanded: String
        if pattern.hasPrefix("~/") {
            expanded = NSHomeDirectory() + String(pattern.dropFirst())
        } else if pattern.hasPrefix("/") {
            expanded = pattern
        } else {
            expanded = baseDirectory.appendingPathComponent(pattern).path
        }

        let fileManager = FileManager.default
        if !expanded.contains("*") && !expanded.contains("?") {
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: expanded, isDirectory: &isDir), !isDir.boolValue {
                return [URL(fileURLWithPath: expanded)]
            }
            return []
        }

        let url = URL(fileURLWithPath: expanded)
        let dirURL = url.deletingLastPathComponent()
        let filePattern = url.lastPathComponent
        guard let items = try? fileManager.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return items
            .filter { item in
                let name = item.lastPathComponent
                return fnmatch(filePattern, name, 0) == 0
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Tmux Session Output Parsing

    /// Parse `tmux list-sessions -F` output (and optional pane command section).
    /// Supports both the printable `::|::` delimiter (immune to tmux's tab->underscore
    /// sanitization) and legacy tab-separated lines.
    static func parseTmuxSessions(_ output: String) -> [TmuxSessionInfo] {
        let parts = output.components(separatedBy: panesSeparator)
        let sessionsSection = parts.first ?? output
        let panesSection = parts.count > 1 ? parts[1] : ""

        var commandsBySession: [String: [String]] = [:]
        var pathsBySession: [String: [String]] = [:]
        if !panesSection.isEmpty {
            for rawLine in panesSection.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty else { continue }
                let fields = splitTmuxFields(line)
                guard fields.count >= 2 else { continue }
                let sessionName = fields[0].trimmingCharacters(in: .whitespaces)
                let command = fields[1].trimmingCharacters(in: .whitespaces)
                guard !sessionName.isEmpty else { continue }
                if !command.isEmpty {
                    commandsBySession[sessionName, default: []].append(command)
                }
                if fields.count >= 3 {
                    let path = fields[2].trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty {
                        pathsBySession[sessionName, default: []].append(path)
                    }
                }
            }
        }

        var sessions: [TmuxSessionInfo] = []
        var seen: Set<String> = []

        for rawLine in sessionsSection.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let fields = splitTmuxFields(line)
            let name = fields[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }

            let windowCount = fields.count > 1 ? (Int(fields[1]) ?? 1) : 1
            let attachedCount = fields.count > 2 ? (Int(fields[2]) ?? 0) : 0
            let created = fields.count > 3 ? TimeInterval(fields[3]) : nil
            let activity = fields.count > 4 ? TimeInterval(fields[4]) : nil

            sessions.append(TmuxSessionInfo(
                name: name,
                windowCount: max(1, windowCount),
                isAttached: attachedCount > 0,
                createdTimestamp: created,
                lastActivityTimestamp: activity,
                paneCommands: commandsBySession[name] ?? [],
                panePaths: pathsBySession[name] ?? []
            ))
        }

        return RemoteTmuxSessionSelector.sortByRecentActivity(sessions)
    }

    private static func splitTmuxFields(_ line: String) -> [String] {
        if line.contains(fieldSeparator) {
            return line.components(separatedBy: fieldSeparator)
        }
        return line.components(separatedBy: "\t")
    }

    /// Parse session names confirmed killed by `buildKillSessionsArguments`.
    static func parseKilledSessions(_ output: String) -> [String] {
        output.components(separatedBy: .newlines).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix(killedPrefix) else { return nil }
            let name = String(line.dropFirst(killedPrefix.count))
            return name.isEmpty ? nil : name
        }
    }

    static func isNoTmuxServerMessage(_ stderr: String) -> Bool {
        let lowered = stderr.lowercased()
        return lowered.contains("no server running")
            || lowered.contains("no sessions")
            || lowered.contains("failed to connect to server")
            || lowered.contains("error connecting to")
    }

    static func isTmuxMissingMessage(_ stderr: String, exitCode: Int32) -> Bool {
        let lowered = stderr.lowercased()
        return exitCode == 127
            || lowered.contains("tmux: command not found")
            || lowered.contains("tmux: not found")
    }

    // MARK: - Live SSH Discovery

    func cancelFetch() {
        lock.lock()
        let process = activeProcess
        activeProcess = nil
        lock.unlock()
        if let process, process.isRunning {
            process.terminate()
        }
    }

    func fetchSessions(
        host: String,
        completion: @escaping (Result<[TmuxSessionInfo], RemoteTmuxServiceError>) -> Void
    ) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { completion(.failure(.emptyHost)) }
            return
        }

        cancelFetch()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.buildListSessionsArguments(host: trimmed)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        lock.lock()
        activeProcess = process
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try process.run()
            } catch {
                self?.clearActiveProcess(process)
                DispatchQueue.main.async {
                    completion(.failure(.sshFailed(message: error.localizedDescription)))
                }
                return
            }

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let wasCancelled = self?.clearActiveProcess(process) ?? false
            if wasCancelled || process.terminationReason == .uncaughtSignal {
                DispatchQueue.main.async { completion(.failure(.cancelled)) }
                return
            }

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = (String(data: stderrData, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let status = process.terminationStatus

            Self.log.info(
                "ssh list-sessions host=\(trimmed, privacy: .public) status=\(status, privacy: .public)"
            )

            if status == 0 {
                let sessions = Self.parseTmuxSessions(stdout)
                DispatchQueue.main.async { completion(.success(sessions)) }
                return
            }

            if Self.isNoTmuxServerMessage(stderr) {
                DispatchQueue.main.async { completion(.success([])) }
                return
            }

            if Self.isTmuxMissingMessage(stderr, exitCode: status) {
                DispatchQueue.main.async { completion(.failure(.tmuxNotInstalled(host: trimmed))) }
                return
            }

            let message = stderr.isEmpty
                ? "SSH to \(trimmed) failed (exit code \(status))."
                : stderr
            DispatchQueue.main.async { completion(.failure(.sshFailed(message: message))) }
        }
    }

    /// Kill one or more remote tmux sessions over SSH and return the names confirmed killed.
    func killSessions(
        host: String,
        sessionNames: [String],
        completion: @escaping (Result<[String], RemoteTmuxServiceError>) -> Void
    ) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { completion(.failure(.emptyHost)) }
            return
        }
        guard !sessionNames.isEmpty else {
            DispatchQueue.main.async { completion(.success([])) }
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.buildKillSessionsArguments(host: trimmed, sessionNames: sessionNames)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(.sshFailed(message: error.localizedDescription)))
                }
                return
            }

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = (String(data: stderrData, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let killed = Self.parseKilledSessions(stdout)

            Self.log.info(
                "ssh kill-sessions host=\(trimmed, privacy: .public) killed=\(killed.count, privacy: .public)"
            )

            if !killed.isEmpty || process.terminationStatus == 0 {
                DispatchQueue.main.async { completion(.success(killed)) }
            } else {
                let message = stderr.isEmpty
                    ? "Failed to kill sessions on \(trimmed) (exit code \(process.terminationStatus))."
                    : stderr
                DispatchQueue.main.async { completion(.failure(.sshFailed(message: message))) }
            }
        }
    }

    /// Capture recent lines from a remote tmux session's active pane for inline inspection.
    func capturePanePreview(
        host: String,
        session: String,
        maxLines: Int = 12,
        completion: @escaping (Result<String, RemoteTmuxServiceError>) -> Void
    ) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            DispatchQueue.main.async { completion(.failure(.emptyHost)) }
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = Self.buildCapturePaneArguments(host: trimmed, session: session)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try process.run()
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(.sshFailed(message: error.localizedDescription)))
                }
                return
            }

            let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let stdout = String(data: stdoutData, encoding: .utf8) ?? ""
            let stderr = (String(data: stderrData, encoding: .utf8) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if process.terminationStatus == 0 {
                let preview = Self.trimPanePreview(stdout, maxLines: maxLines)
                DispatchQueue.main.async { completion(.success(preview)) }
            } else {
                let message = stderr.isEmpty ? "Could not capture pane output." : stderr
                DispatchQueue.main.async { completion(.failure(.sshFailed(message: message))) }
            }
        }
    }

    @discardableResult
    private func clearActiveProcess(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if activeProcess === process {
            activeProcess = nil
            return false
        }
        return true
    }
}
