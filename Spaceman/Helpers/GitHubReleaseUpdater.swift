//
//  GitHubReleaseUpdater.swift
//  Spaceman
//
//  Checks GitHub Releases for `brandon-7/Spaceman` instead of upstream Sparkle,
//  updates the menu bar badge when a newer fork release is published, and lets
//  the user download the universal archive directly.
//

import Cocoa
import Foundation
import os.log

struct GitHubReleaseInfo: Equatable {
    let tagName: String
    let title: String
    let notes: String
    let htmlURL: URL
    let downloadURL: URL?
    let publishedAt: Date?

    /// Extract the trailing commit hash from tags like `workspace-hotkeys-9e54ee2`.
    var commitShortSHA: String? {
        let suffix = tagName.split(separator: "-").last.map(String.init) ?? ""
        guard suffix.count >= 6, suffix.count <= 12,
              suffix.allSatisfy({ $0.isHexDigit })
        else { return nil }
        return suffix.lowercased()
    }

    var badgeLabel: String {
        if let sha = commitShortSHA {
            return String(sha.prefix(7))
        }
        return tagName
    }
}

final class GitHubReleaseUpdater {
    static let defaultRepository = "brandon-7/Spaceman"
    private static let log = Logger(subsystem: Constants.AppInfo.bundleId, category: "updater")
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    var onAvailableUpdateChanged: ((GitHubReleaseInfo?) -> Void)?

    private let repository: String
    private let session: URLSession
    private var periodicTimer: Timer?
    private(set) var latestAvailableUpdate: GitHubReleaseInfo?

    init(repository: String = GitHubReleaseUpdater.defaultRepository, session: URLSession = .shared) {
        self.repository = repository
        self.session = session
    }

    deinit {
        periodicTimer?.invalidate()
    }

    func startScheduledChecks() {
        periodicTimer?.invalidate()
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            self?.checkForUpdates(userInitiated: false)
        }
        periodicTimer = Timer.scheduledTimer(
            withTimeInterval: Self.checkInterval, repeats: true
        ) { [weak self] _ in
            self?.checkForUpdates(userInitiated: false)
        }
    }

    // MARK: - Pure Testable Parsing & Comparison

    static func parseLatestReleaseJSON(_ data: Data) -> GitHubReleaseInfo? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tagName = json["tag_name"] as? String, !tagName.isEmpty,
              let htmlURLString = json["html_url"] as? String,
              let htmlURL = URL(string: htmlURLString)
        else { return nil }

        let title = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? tagName
        let notes = (json["body"] as? String) ?? ""

        var publishedAt: Date?
        if let publishedString = json["published_at"] as? String {
            let formatter = ISO8601DateFormatter()
            publishedAt = formatter.date(from: publishedString)
        }

        var downloadURL: URL?
        if let assets = json["assets"] as? [[String: Any]] {
            let preferred = assets.first { asset in
                let name = (asset["name"] as? String ?? "").lowercased()
                return name.hasSuffix(".zip") || name.hasSuffix(".dmg")
            } ?? assets.first
            if let rawURL = preferred?["browser_download_url"] as? String {
                downloadURL = URL(string: rawURL)
            }
        }

        return GitHubReleaseInfo(
            tagName: tagName,
            title: title,
            notes: notes,
            htmlURL: htmlURL,
            downloadURL: downloadURL,
            publishedAt: publishedAt
        )
    }

    /// Decide whether `release` is newer than the running app build.
    static func isNewer(
        release: GitHubReleaseInfo,
        currentCommit: String?,
        currentBuildDate: Date?
    ) -> Bool {
        let normalizedCurrent = currentCommit?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if let normalizedCurrent, !normalizedCurrent.isEmpty,
           let releaseSHA = release.commitShortSHA {
            if releaseSHA.hasPrefix(normalizedCurrent) || normalizedCurrent.hasPrefix(releaseSHA) {
                return false
            }
            if let published = release.publishedAt, let buildDate = currentBuildDate {
                // Allow a small clock/build-to-publish cushion so a local build from a newer commit
                // isn't mistakenly flagged as older than an earlier release.
                return published > buildDate.addingTimeInterval(120)
            }
            return true
        }

        if let published = release.publishedAt, let buildDate = currentBuildDate {
            return published > buildDate.addingTimeInterval(120)
        }
        return false
    }

    static var currentBundleCommit: String? {
        Bundle.main.object(forInfoDictionaryKey: "SpacemanGitCommit") as? String
    }

    static var currentBundleBuildDate: Date? {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "SpacemanBuildTimestamp") as? String {
            let formatter = ISO8601DateFormatter()
            if let parsed = formatter.date(from: raw) {
                return parsed
            }
        }
        let dateStr = compilationDate() as String
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.date(from: dateStr)
    }

    // MARK: - Live Check & Alerts

    func checkForUpdates(userInitiated: Bool) {
        guard let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest") else {
            return
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Spaceman-Fork-Updater", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        session.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                Self.log.notice("Update check error: \(error.localizedDescription, privacy: .public)")
                if userInitiated {
                    DispatchQueue.main.async {
                        self.presentErrorAlert(error.localizedDescription)
                    }
                }
                return
            }

            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                let message = "GitHub returned HTTP \(http.statusCode)."
                Self.log.notice("Update check status=\(http.statusCode, privacy: .public)")
                if userInitiated {
                    DispatchQueue.main.async { self.presentErrorAlert(message) }
                }
                return
            }

            guard let data, let release = Self.parseLatestReleaseJSON(data) else {
                if userInitiated {
                    DispatchQueue.main.async {
                        self.presentErrorAlert("Could not parse latest release information from GitHub.")
                    }
                }
                return
            }

            let updateAvailable = Self.isNewer(
                release: release,
                currentCommit: Self.currentBundleCommit,
                currentBuildDate: Self.currentBundleBuildDate
            )

            DispatchQueue.main.async {
                self.latestAvailableUpdate = updateAvailable ? release : nil
                self.onAvailableUpdateChanged?(self.latestAvailableUpdate)

                if userInitiated {
                    if updateAvailable {
                        self.presentUpdateAvailableAlert(release)
                    } else {
                        self.presentUpToDateAlert(latestRelease: release)
                    }
                }
            }
        }.resume()
    }

    private func presentUpdateAvailableAlert(_ release: GitHubReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update Available: \(release.title)"
        let trimmedNotes = release.notes
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmedNotes.count > 420
            ? String(trimmedNotes.prefix(420)) + "…"
            : trimmedNotes
        alert.informativeText = preview.isEmpty
            ? "A newer build (\(release.tagName)) is available on \(repository)."
            : preview
        alert.addButton(withTitle: "Download Latest")
        alert.addButton(withTitle: "Release Page")
        alert.addButton(withTitle: "Later")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSWorkspace.shared.open(release.downloadURL ?? release.htmlURL)
        } else if response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(release.htmlURL)
        }
    }

    private func presentUpToDateAlert(latestRelease: GitHubReleaseInfo) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "You're up to date!"
        let buildLabel = Self.currentBundleCommit.map { "commit \($0)" } ?? "current build"
        alert.informativeText = "Running \(buildLabel) — latest release on \(repository) is \(latestRelease.tagName)."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Open Releases")
        if alert.runModal() == .alertSecondButtonReturn {
            NSWorkspace.shared.open(latestRelease.htmlURL)
        }
    }

    private func presentErrorAlert(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
