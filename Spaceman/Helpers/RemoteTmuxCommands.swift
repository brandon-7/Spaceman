//
//  RemoteTmuxCommands.swift
//  Spaceman
//
//  AppleScript commands for Remote Tmux launching/closing and general monitor window tiling:
//
//    tell application "Spaceman" to open remote tmux "p26" on display "LG" using layout "grid"
//    tell application "Spaceman" to close remote tmux "p26"
//    tell application "Spaceman" to tile windows using layout "master"
//

import Cocoa
import Foundation

// MARK: - Open Remote Tmux Command

@objc(OpenRemoteTmuxCommand)
class OpenRemoteTmuxCommand: SpacemanScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let delegate = AppDelegate.shared else {
            return fail(Self.eventFailedError, "Spaceman is not ready")
        }
        guard let rawHost = directParameter as? String else {
            return fail(Self.coercionFailedError, "Host name must be a string (e.g. \"p26\")")
        }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return fail(Self.coercionFailedError, "Host name cannot be empty")
        }

        let displayArg = evaluatedArguments?["display"]
        let layoutArg = evaluatedArguments?["layout"] as? String
        let sessionsArg = evaluatedArguments?["sessions"] as? String

        let layout = WindowTiler.parseLayoutName(layoutArg)
        if layoutArg != nil && layout == nil {
            return fail(
                Self.coercionFailedError,
                "Unknown layout \"\(layoutArg ?? "")\" — use grid, master, columns, or rows"
            )
        }

        let explicitSessions: [String]? = sessionsArg.map { raw in
            raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        suspendExecution()
        delegate.scriptOpenRemoteTmux(
            host: host,
            displayArg: displayArg,
            layout: layout,
            explicitSessions: explicitSessions
        ) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let summary):
                self.resumeExecution(withResult: summary)
            case .failure(let message):
                self.scriptErrorNumber = Self.eventFailedError
                self.scriptErrorString = message.localizedDescription
                self.resumeExecution(withResult: nil)
            }
        }
        return nil
    }
}

// MARK: - Close Remote Tmux Command

@objc(CloseRemoteTmuxCommand)
class CloseRemoteTmuxCommand: SpacemanScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let delegate = AppDelegate.shared else {
            return fail(Self.eventFailedError, "Spaceman is not ready")
        }
        guard let rawHost = directParameter as? String else {
            return fail(Self.coercionFailedError, "Host name must be a string (e.g. \"p26\")")
        }
        let host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return fail(Self.coercionFailedError, "Host name cannot be empty")
        }

        suspendExecution()
        delegate.scriptCloseRemoteTmux(host: host) { [weak self] closedCount, error in
            guard let self else { return }
            if let error {
                self.scriptErrorNumber = Self.eventFailedError
                self.scriptErrorString = error
                self.resumeExecution(withResult: nil)
            } else {
                self.resumeExecution(withResult: NSNumber(value: closedCount))
            }
        }
        return nil
    }
}

// MARK: - Tile Windows Command

@objc(TileWindowsCommand)
class TileWindowsCommand: SpacemanScriptCommand {
    override func performDefaultImplementation() -> Any? {
        guard let delegate = AppDelegate.shared else {
            return fail(Self.eventFailedError, "Spaceman is not ready")
        }
        let layoutArg = evaluatedArguments?["layout"] as? String
        let layout = WindowTiler.parseLayoutName(layoutArg)
        if layoutArg != nil && layout == nil {
            return fail(
                Self.coercionFailedError,
                "Unknown layout \"\(layoutArg ?? "")\" — use grid, master, columns, or rows"
            )
        }
        if !delegate.scriptTileWindows(layout: layout) {
            return fail(Self.eventFailedError, "Could not tile windows (check Accessibility permission)")
        }
        return nil
    }
}
