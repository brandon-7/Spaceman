//
//  RemoteTmuxTests.swift
//  SpacemanTests
//
//  Unit tests for SSH config parsing, tmux output parsing, shell quoting,
//  window tag matching, tiling geometry, and RemoteTmuxViewModel state.
//

import XCTest
@testable import Spaceman

final class RemoteTmuxTests: XCTestCase {

    // MARK: - SSH Config Parsing

    func testParseSSHConfigExtractsConcreteHostsAndMetadata() {
        let config = """
        # Global defaults should be ignored
        Host *
            ServerAliveInterval 60
            User fallback

        Host p26
            HostName 10.0.0.26
            User brandon

        Host a24 gpu-box *.internal !bad-host
            HostName=10.0.0.24
            User=ml

        Host p26
            Port 2222
        """
        var visited: Set<String> = []
        let hosts = RemoteTmuxService.parseSSHConfig(config, baseDirectory: nil, visited: &visited)

        XCTAssertEqual(hosts.map(\.alias), ["p26", "a24", "gpu-box"])
        XCTAssertEqual(hosts[0].hostName, "10.0.0.26")
        XCTAssertEqual(hosts[0].user, "brandon")
        XCTAssertEqual(hosts[0].subtitle, "brandon@10.0.0.26")
        XCTAssertEqual(hosts[1].hostName, "10.0.0.24")
        XCTAssertEqual(hosts[1].user, "ml")
        XCTAssertEqual(hosts[2].hostName, "10.0.0.24")
        XCTAssertEqual(hosts[2].user, "ml")
    }

    func testParseSSHConfigFollowsIncludeGlobAndAvoidsCycles() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spaceman-ssh-\(UUID().uuidString)")
        let subDir = tempDir.appendingPathComponent("config.d")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainConfig = tempDir.appendingPathComponent("config")
        let extraConfig = subDir.appendingPathComponent("work.conf")

        try """
        Include config.d/*.conf
        Host p26
            HostName 10.1.2.26
        """.write(to: mainConfig, atomically: true, encoding: .utf8)

        try """
        Include ../config
        Host a24
            HostName 10.1.2.24
            User dev
        """.write(to: extraConfig, atomically: true, encoding: .utf8)

        var visited: Set<String> = []
        let hosts = RemoteTmuxService.loadSSHConfigHosts(from: mainConfig, visited: &visited)

        XCTAssertEqual(hosts.map(\.alias), ["a24", "p26"])
        XCTAssertEqual(hosts[0].subtitle, "dev@10.1.2.24")
        XCTAssertEqual(hosts[1].subtitle, "10.1.2.26")
    }

    // MARK: - Tmux Output Parsing

    func testParseTmuxSessionsParsesPrintableDelimiterAndTabFallback() {
        let output = """
        11::|::1::|::1::|::1796190354::|::1796413096
        eval::|::1::|::0::|::1796190100::|::1796411000
        logs:gpu::|::4::|::2::|::1796190200::|::1796415000
        11::|::9::|::0::|::1796190300::|::1796416000
        ---SPACEMAN_TMUX_PANES---
        11::|::zsh
        11::|::codex
        11::|::zsh
        logs:gpu::|::tail
        eval::|::bash
        """
        let sessions = RemoteTmuxService.parseTmuxSessions(output)

        // Sorted most-recently-active first: logs:gpu (15000), 11 (13096), eval (11000)
        XCTAssertEqual(sessions.map(\.name), ["logs:gpu", "11", "eval"])
        XCTAssertEqual(sessions[0].windowCount, 4)
        XCTAssertTrue(sessions[0].isAttached)
        XCTAssertEqual(sessions[0].paneCommandsSummary, "tail")

        XCTAssertEqual(sessions[1].windowCount, 1)
        XCTAssertTrue(sessions[1].isAttached)
        XCTAssertEqual(sessions[1].windowCountLabel, "1 win")
        // Non-shell command prioritized ahead of idle shell, deduplicated
        XCTAssertEqual(sessions[1].paneCommandsSummary, "codex · zsh")

        XCTAssertEqual(sessions[2].windowCount, 1)
        XCTAssertFalse(sessions[2].isAttached)
        XCTAssertEqual(sessions[2].paneCommandsSummary, "bash")

        // Verify legacy tab-delimited format still parses
        let legacy = RemoteTmuxService.parseTmuxSessions("dev\t2\t1\t1700000000\t1700001000")
        XCTAssertEqual(legacy.map(\.name), ["dev"])
        XCTAssertEqual(legacy[0].windowCount, 2)
    }

    func testKillSessionsCommandAndOutputParsing() {
        let args = RemoteTmuxService.buildKillSessionsArguments(
            host: "p26", sessionNames: ["old-exp", "o'brien"]
        )
        XCTAssertEqual(args[args.count - 2], "p26")
        let remoteCmd = args.last ?? ""
        XCTAssertTrue(remoteCmd.contains("tmux kill-session -t '=old-exp'"))
        XCTAssertTrue(remoteCmd.contains("tmux kill-session -t '=o'\\''brien'"))

        let parsed = RemoteTmuxService.parseKilledSessions("""
        KILLED:old-exp
        some warning line
        KILLED:o'brien
        """)
        XCTAssertEqual(parsed, ["old-exp", "o'brien"])
    }

    func testStaleDetectionAndRelativeActivityLabels() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let recent = TmuxSessionInfo(
            name: "recent", windowCount: 1, isAttached: false,
            createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - 300
        )
        let attachedOld = TmuxSessionInfo(
            name: "attached-old", windowCount: 1, isAttached: true,
            createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - 20 * 86_400
        )
        let stale = TmuxSessionInfo(
            name: "stale", windowCount: 1, isAttached: false,
            createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - 10 * 86_400
        )

        XCTAssertFalse(recent.isStale(now: now, threshold: .sevenDays))
        XCTAssertFalse(attachedOld.isStale(now: now, threshold: .sevenDays))
        XCTAssertTrue(stale.isStale(now: now, threshold: .sevenDays))
        XCTAssertFalse(stale.isStale(now: now, threshold: .fourteenDays))

        XCTAssertEqual(recent.relativeActivityLabel(now: now), "5m ago")
        XCTAssertEqual(stale.relativeActivityLabel(now: now), "10d ago")
        XCTAssertEqual(attachedOld.relativeActivityLabel(now: now), "2w ago")
    }

    func testDefaultSelectionSelectsOnlyRecentAndCapsAtMax() {
        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let sessions: [TmuxSessionInfo] = (0..<8).map { idx in
            TmuxSessionInfo(
                name: "active-\(idx)", windowCount: 1, isAttached: false,
                createdTimestamp: nil,
                lastActivityTimestamp: now.timeIntervalSince1970 - Double(idx * 600)
            )
        } + [
            TmuxSessionInfo(
                name: "stale-old", windowCount: 1, isAttached: false,
                createdTimestamp: nil,
                lastActivityTimestamp: now.timeIntervalSince1970 - 15 * 86_400
            )
        ]

        let sorted = RemoteTmuxSessionSelector.sortByRecentActivity(sessions)
        let selected = RemoteTmuxSessionSelector.defaultSelection(
            from: sorted, now: now, staleThreshold: .sevenDays, maxAutoSelect: .six
        )
        XCTAssertEqual(selected.count, 6)
        XCTAssertTrue(selected.contains("active-0"))
        XCTAssertTrue(selected.contains("active-5"))
        XCTAssertFalse(selected.contains("active-6"))
        XCTAssertFalse(selected.contains("stale-old"))

        let unlimited = RemoteTmuxSessionSelector.defaultSelection(
            from: sorted, now: now, staleThreshold: .sevenDays, maxAutoSelect: .unlimited
        )
        XCTAssertEqual(unlimited.count, 8)
        XCTAssertFalse(unlimited.contains("stale-old"))
    }

    func testTmuxErrorDetection() {
        XCTAssertTrue(RemoteTmuxService.isNoTmuxServerMessage("no server running on /tmp/tmux-1000/default"))
        XCTAssertTrue(RemoteTmuxService.isNoTmuxServerMessage("error connecting to /private/tmp/tmux-501/default"))
        XCTAssertFalse(RemoteTmuxService.isNoTmuxServerMessage("Permission denied (publickey)."))

        XCTAssertTrue(RemoteTmuxService.isTmuxMissingMessage("bash: tmux: command not found", exitCode: 127))
        XCTAssertTrue(RemoteTmuxService.isTmuxMissingMessage("", exitCode: 127))
        XCTAssertFalse(RemoteTmuxService.isTmuxMissingMessage("no server running", exitCode: 1))
    }

    // MARK: - Shell Quoting & Window Tagging

    func testShellQuotingAndAttachCommand() {
        XCTAssertEqual(RemoteTmuxService.shellQuote("p26"), "'p26'")
        XCTAssertEqual(RemoteTmuxService.shellQuote("o'brien"), "'o'\\''brien'")

        let attach = RemoteTmuxService.buildAttachCommand(host: "p26", session: "dev", createIfMissing: false)
        XCTAssertTrue(attach.contains("/usr/bin/ssh -t"))
        XCTAssertTrue(attach.contains("'p26'"))
        XCTAssertTrue(attach.contains("tmux attach-session -t"))
        XCTAssertTrue(attach.contains("=dev"))

        let create = RemoteTmuxService.buildAttachCommand(host: "a24", session: "main", createIfMissing: true)
        XCTAssertTrue(create.contains("tmux new-session -A -s"))
        XCTAssertTrue(create.contains("main"))
    }

    func testWindowTagExtraction() {
        let tag = RemoteTmuxService.windowTag(host: "p26", session: "train-v2")
        XCTAssertEqual(tag, "[p26:train-v2]")
        XCTAssertEqual(
            RemoteTmuxLauncher.extractSessionName(fromTitle: "Ghostty — [p26:train-v2]", host: "p26"),
            "train-v2"
        )
        XCTAssertNil(
            RemoteTmuxLauncher.extractSessionName(fromTitle: "[a24:train-v2]", host: "p26")
        )
    }

    // MARK: - Tiling Geometry

    func testAXVisibleFrameConversionPrimaryAndAboveSecondary() {
        // Primary display 1500x1000, menu bar 30pt, dock 60pt at bottom -> visibleFrame y=60, h=910
        let primaryVisible = CGRect(x: 0, y: 60, width: 1500, height: 910)
        let primaryAX = RemoteTmuxTileCalculator.axVisibleFrame(
            visibleFrame: primaryVisible, primaryScreenHeight: 1000
        )
        XCTAssertEqual(primaryAX, CGRect(x: 0, y: 30, width: 1500, height: 910))

        // Secondary monitor directly above primary: y=1000..2000, menu bar 30pt -> maxY=1970
        let upperVisible = CGRect(x: 0, y: 1000, width: 2560, height: 970)
        let upperAX = RemoteTmuxTileCalculator.axVisibleFrame(
            visibleFrame: upperVisible, primaryScreenHeight: 1000
        )
        XCTAssertEqual(upperAX, CGRect(x: 0, y: -970, width: 2560, height: 970))
    }

    func testAutoGridProducesNonOverlappingFramesInsideBounds() {
        let bounds = CGRect(x: 0, y: 30, width: 1600, height: 960)

        for count in 1...9 {
            let frames = RemoteTmuxTileCalculator.computeFrames(
                count: count, in: bounds, layout: .autoGrid, gap: 8, padding: 8
            )
            XCTAssertEqual(frames.count, count, "Expected \(count) frames")
            for idx in 0..<frames.count {
                XCTAssertTrue(bounds.contains(frames[idx]), "Frame \(idx) out of bounds for count=\(count)")
                XCTAssertGreaterThan(frames[idx].width, 100)
                XCTAssertGreaterThan(frames[idx].height, 100)
                for other in (idx + 1)..<frames.count {
                    XCTAssertFalse(
                        frames[idx].intersects(frames[other]),
                        "Frames \(idx) and \(other) overlap for count=\(count)"
                    )
                }
            }
        }
    }

    func testAutoGridFiveSessionsUsesThreePlusTwoBalancedRows() {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let frames = RemoteTmuxTileCalculator.computeFrames(
            count: 5, in: bounds, layout: .autoGrid, gap: 10, padding: 10
        )
        XCTAssertEqual(frames.count, 5)
        // Top row has 3 windows at the same Y; bottom row has 2 wider windows at a larger Y.
        XCTAssertEqual(frames[0].minY, frames[1].minY)
        XCTAssertEqual(frames[1].minY, frames[2].minY)
        XCTAssertEqual(frames[3].minY, frames[4].minY)
        XCTAssertGreaterThan(frames[3].minY, frames[0].maxY)
        XCTAssertGreaterThan(frames[3].width, frames[0].width)
    }

    func testMasterStackLayoutGivesLeftColumnPrimaryWidth() {
        let bounds = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let frames = RemoteTmuxTileCalculator.computeFrames(
            count: 4, in: bounds, layout: .masterStack, gap: 10, padding: 10
        )
        XCTAssertEqual(frames.count, 4)
        XCTAssertGreaterThan(frames[0].width, frames[1].width)
        XCTAssertEqual(frames[0].height, 980, accuracy: 1)
        // Remaining 3 stacked on the right
        XCTAssertEqual(frames[1].minX, frames[2].minX)
        XCTAssertEqual(frames[2].minX, frames[3].minX)
        XCTAssertLessThan(frames[1].maxY, frames[2].minY)
        XCTAssertLessThan(frames[2].maxY, frames[3].minY)
    }

    // MARK: - ViewModel State

    func testViewModelActionTitleReflectsReuseAndSelection() throws {
        let suiteName = "RemoteTmuxTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spaces = [
            Space(displayID: "D1", spaceID: "1", spaceName: "Web", spaceNumber: 1,
                  spaceLabel: "1", isCurrentSpace: true, isFullScreen: false),
            Space(displayID: "D1", spaceID: "2", spaceName: "Dev", spaceNumber: 2,
                  spaceLabel: "2", isCurrentSpace: false, isFullScreen: false)
        ]
        let model = RemoteTmuxViewModel(
            spaces: spaces,
            focusedDisplayID: "D1",
            defaults: defaults,
            initialHosts: [SSHHostEntry(alias: "p26", hostName: "10.0.0.26", user: nil, isRecent: true)]
        )

        XCTAssertEqual(model.hostInput, "p26")
        XCTAssertEqual(model.selectedSpaceID, "1")

        model.sessions = [
            TmuxSessionInfo(name: "train", windowCount: 2, isAttached: true,
                            createdTimestamp: nil, lastActivityTimestamp: nil),
            TmuxSessionInfo(name: "eval", windowCount: 1, isAttached: false,
                            createdTimestamp: nil, lastActivityTimestamp: nil)
        ]
        model.selectedSessionNames = ["train", "eval"]
        XCTAssertEqual(model.primaryActionTitle, "Open & Tile 2 Sessions")

        model.openSessionNames = ["train"]
        XCTAssertEqual(model.primaryActionTitle, "Open 1 & Tile 2")

        model.openSessionNames = ["train", "eval"]
        XCTAssertEqual(model.primaryActionTitle, "Re-tile 2 Windows")

        model.reuseExistingWindows = false
        XCTAssertEqual(model.primaryActionTitle, "Open & Tile 2 Sessions")
    }

    func testViewModelSmartSelectionAndAllStaleSwitchesToStaleTab() throws {
        let suiteName = "RemoteTmuxTests-Stale-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let now = Date(timeIntervalSince1970: 2_000_000_000)
        let model = RemoteTmuxViewModel(
            spaces: [],
            defaults: defaults,
            initialHosts: [],
            nowProvider: { now }
        )

        // All stale -> automatically lands on `.stale` tab with nothing auto-selected
        let allStale = [
            TmuxSessionInfo(
                name: "old-1", windowCount: 1, isAttached: false,
                createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - 10 * 86_400
            ),
            TmuxSessionInfo(
                name: "old-2", windowCount: 2, isAttached: false,
                createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - 20 * 86_400
            )
        ]
        model.applyFetchedSessions(allStale, host: "p26")
        XCTAssertEqual(model.sessionFilter, .stale)
        XCTAssertTrue(model.selectedSessionNames.isEmpty)
        XCTAssertEqual(model.staleSessions.count, 2)
        XCTAssertNotNil(model.smartSelectionNotice)

        // Mix of 9 active + 1 stale -> selects top 6 active, warns only if user selects > 8
        let mixed = (0..<9).map { idx in
            TmuxSessionInfo(
                name: "act-\(idx)", windowCount: 1, isAttached: false,
                createdTimestamp: nil, lastActivityTimestamp: now.timeIntervalSince1970 - Double(idx * 60)
            )
        } + [allStale[0]]

        model.applyFetchedSessions(mixed, host: "p26")
        XCTAssertEqual(model.sessionFilter, .all)
        XCTAssertEqual(model.selectedCount, 6)
        XCTAssertNil(model.largeSelectionWarning)

        model.selectAllSessions()
        XCTAssertEqual(model.selectedCount, 10)
        XCTAssertNotNil(model.largeSelectionWarning)
    }

    func testDisplayResolverDisambiguatesDuplicateNamesAndSwitchingMonitorUpdatesSpace() throws {
        let suiteName = "RemoteTmuxTests-Displays-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spaces = [
            Space(displayID: "D1", spaceID: "1", spaceName: "Web", spaceNumber: 1,
                  spaceLabel: "1", isCurrentSpace: true, isFullScreen: false),
            Space(displayID: "D1", spaceID: "2", spaceName: "Dev", spaceNumber: 2,
                  spaceLabel: "2", isCurrentSpace: false, isFullScreen: false),
            Space(displayID: "D2", spaceID: "3", spaceName: "Ext", spaceNumber: 3,
                  spaceLabel: "1", isCurrentSpace: true, isFullScreen: false)
        ]
        let screens = [
            ScreenDescriptor(displayID: "D1", localizedName: "DELL U2723QE",
                             frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), isMain: true),
            ScreenDescriptor(displayID: "D2", localizedName: "DELL U2723QE",
                             frame: CGRect(x: 2560, y: 0, width: 2560, height: 1440), isMain: false)
        ]

        let model = RemoteTmuxViewModel(
            spaces: spaces,
            focusedDisplayID: "D1",
            screens: screens,
            defaults: defaults,
            initialHosts: []
        )

        XCTAssertTrue(model.hasMultipleDisplays)
        XCTAssertEqual(model.displays.map(\.name), ["DELL U2723QE (Left)", "DELL U2723QE (Right)"])
        XCTAssertEqual(model.selectedDisplayID, "D1")
        XCTAssertEqual(model.selectedSpaceID, "1")
        XCTAssertEqual(model.spacesOnSelectedDisplay.map(\.spaceID), ["1", "2"])

        // Switching to the second monitor automatically picks its active space
        model.selectedDisplayID = "D2"
        XCTAssertEqual(model.selectedSpaceID, "3")
        XCTAssertEqual(model.spacesOnSelectedDisplay.map(\.spaceID), ["3"])
        XCTAssertEqual(model.targetSpace?.displayID, "D2")
    }

    // MARK: - Pane Paths, Capture Preview & Per-Host Presets

    func testPanePathShorteningAndThreeFieldParsing() {
        XCTAssertEqual(TmuxSessionInfo.shortenRemotePath("/home/brandon"), "~")
        XCTAssertEqual(TmuxSessionInfo.shortenRemotePath("/home/brandon/src/Spaceman/"), "~/src/Spaceman")
        XCTAssertEqual(TmuxSessionInfo.shortenRemotePath("/Users/brandon/a/b/c/proj"), "…/c/proj")
        XCTAssertEqual(TmuxSessionInfo.shortenRemotePath("/var/log"), "/var/log")

        let output = """
        19::|::2::|::1::|::1796235907::|::1796418040
        ---SPACEMAN_TMUX_PANES---
        19::|::bash::|::/home/brandon
        19::|::agy::|::/home/brandon/src/Spaceman
        """
        let sessions = RemoteTmuxService.parseTmuxSessions(output)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].paneCommandsSummary, "agy · bash")
        // Concrete repo path preferred over bare home directory
        XCTAssertEqual(sessions[0].primaryFolderSummary, "~/src/Spaceman")
    }

    func testTrimPanePreviewAndCaptureArguments() {
        let args = RemoteTmuxService.buildCapturePaneArguments(host: "p26", session: "19")
        XCTAssertTrue((args.last ?? "").contains("tmux capture-pane -p -t '=19:'"))

        let raw = "\n\nline 1\nline 2\nline 3\n   \n\n"
        XCTAssertEqual(RemoteTmuxService.trimPanePreview(raw, maxLines: 2), "line 2\nline 3")
        XCTAssertEqual(RemoteTmuxService.trimPanePreview("  \n\n "), "(empty pane)")
    }

    func testPerHostPresetSavedAndRestoredAcrossHosts() throws {
        let suiteName = "RemoteTmuxTests-Presets-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let spaces = [
            Space(displayID: "LG", spaceID: "7", spaceName: "2ND", spaceNumber: 7,
                  spaceLabel: "1", isCurrentSpace: true, isFullScreen: false),
            Space(displayID: "GP", spaceID: "8", spaceName: "Vert", spaceNumber: 8,
                  spaceLabel: "1", isCurrentSpace: true, isFullScreen: false)
        ]
        let screens = [
            ScreenDescriptor(displayID: "LG", localizedName: "LG ULTRAGEAR+",
                             frame: CGRect(x: 0, y: 0, width: 2560, height: 1440), isMain: true),
            ScreenDescriptor(displayID: "GP", localizedName: "GP27-FUS",
                             frame: CGRect(x: 2560, y: 0, width: 1440, height: 2560), isMain: false)
        ]

        let model = RemoteTmuxViewModel(
            spaces: spaces, focusedDisplayID: "LG", screens: screens, defaults: defaults, initialHosts: []
        )

        // Configure p26 -> LG + Auto Grid
        model.hostInput = "p26"
        model.selectedDisplayID = "LG"
        model.selectedLayout = .autoGrid
        model.saveCurrentHostPreset()

        // Configure a24 -> GP27-FUS + Rows
        model.hostInput = "a24"
        model.selectedDisplayID = "GP"
        model.selectedLayout = .rows
        model.saveCurrentHostPreset()

        // Switching back to p26 restores LG + Auto Grid
        model.restorePreset(for: "p26")
        XCTAssertEqual(model.selectedDisplayID, "LG")
        XCTAssertEqual(model.selectedLayout, .autoGrid)

        // Switching to a24 restores GP + Rows
        model.restorePreset(for: "a24")
        XCTAssertEqual(model.selectedDisplayID, "GP")
        XCTAssertEqual(model.selectedLayout, .rows)
    }

    // MARK: - WindowTiler & Fork GitHub Releases Updater

    func testWindowTilerCycleAndLayoutParsing() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        let first = WindowTiler.nextCycleLayout(
            lastDisplayID: nil, currentDisplayID: "D1", lastTime: .distantPast, now: start, lastIndex: -1
        )
        XCTAssertEqual(first.layout, .autoGrid)

        let second = WindowTiler.nextCycleLayout(
            lastDisplayID: "D1", currentDisplayID: "D1", lastTime: start,
            now: start.addingTimeInterval(2), lastIndex: first.index
        )
        XCTAssertEqual(second.layout, .masterStack)

        // Switching displays or waiting >8s resets to autoGrid
        let reset = WindowTiler.nextCycleLayout(
            lastDisplayID: "D1", currentDisplayID: "D2", lastTime: start,
            now: start.addingTimeInterval(1), lastIndex: second.index
        )
        XCTAssertEqual(reset.layout, .autoGrid)

        XCTAssertEqual(WindowTiler.parseLayoutName("master"), .masterStack)
        XCTAssertEqual(WindowTiler.parseLayoutName("COLS"), .columns)
        XCTAssertEqual(WindowTiler.parseLayoutName("rows"), .rows)
        XCTAssertEqual(WindowTiler.parseLayoutName("grid"), .autoGrid)
        XCTAssertNil(WindowTiler.parseLayoutName("unknown"))
    }

    func testGitHubReleaseUpdaterParsesAndComparesCommits() throws {
        let json = """
        {
          "tag_name": "workspace-hotkeys-9e54ee2",
          "name": "Spaceman (Remote Tmux — 9e54ee2)",
          "body": "## What's New\\n- Remote Tmux",
          "html_url": "https://github.com/brandon-7/Spaceman/releases/tag/workspace-hotkeys-9e54ee2",
          "published_at": "2026-12-04T21:44:00Z",
          "assets": [
            {
              "name": "Spaceman-workspace-grid-universal.zip",
              "browser_download_url": "https://github.com/brandon-7/Spaceman/releases/download/workspace-hotkeys-9e54ee2/Spaceman-workspace-grid-universal.zip"
            }
          ]
        }
        """
        let data = try XCTUnwrap(json.data(using: .utf8))
        let release = try XCTUnwrap(GitHubReleaseUpdater.parseLatestReleaseJSON(data))

        XCTAssertEqual(release.tagName, "workspace-hotkeys-9e54ee2")
        XCTAssertEqual(release.commitShortSHA, "9e54ee2")
        XCTAssertEqual(release.badgeLabel, "9e54ee2")
        XCTAssertEqual(release.downloadURL?.lastPathComponent, "Spaceman-workspace-grid-universal.zip")

        let earlierBuild = ISO8601DateFormatter().date(from: "2026-12-04T20:00:00Z")
        let laterBuild = ISO8601DateFormatter().date(from: "2026-12-04T22:00:00Z")

        // Same commit -> up to date
        XCTAssertFalse(GitHubReleaseUpdater.isNewer(
            release: release, currentCommit: "9e54ee2", currentBuildDate: earlierBuild
        ))
        // Different commit & release published after build -> update available
        XCTAssertTrue(GitHubReleaseUpdater.isNewer(
            release: release, currentCommit: "ace4dc0", currentBuildDate: earlierBuild
        ))
        // Different commit, but local build is newer than published release -> up to date
        XCTAssertFalse(GitHubReleaseUpdater.isNewer(
            release: release, currentCommit: "deadbeef", currentBuildDate: laterBuild
        ))
    }

    // MARK: - Eternal Terminal (et) Default, Fallback & Caching

    func testResolveTransportDefaultsToETAndCachesSuccessAndFailure() {
        var probeCount = 0
        var recorded: Bool?

        // First run (unknown) where et succeeds -> probes once, caches true, returns .et
        let first = RemoteTmuxService.resolveTransport(
            preference: .auto,
            etPath: "/opt/homebrew/bin/et",
            cachedSupport: nil,
            probe: { probeCount += 1; return true },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(first, .et)
        XCTAssertEqual(probeCount, 1)
        XCTAssertEqual(recorded, true)

        // Cached success -> returns .et without probing again
        let cachedSuccess = RemoteTmuxService.resolveTransport(
            preference: .auto,
            etPath: "/opt/homebrew/bin/et",
            cachedSupport: true,
            probe: { probeCount += 1; return false },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(cachedSuccess, .et)
        XCTAssertEqual(probeCount, 1)

        // First run (unknown) where et fails -> probes once, caches false, falls back to .ssh
        recorded = nil
        let failed = RemoteTmuxService.resolveTransport(
            preference: .auto,
            etPath: "/opt/homebrew/bin/et",
            cachedSupport: nil,
            probe: { probeCount += 1; return false },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(failed, .ssh)
        XCTAssertEqual(probeCount, 2)
        XCTAssertEqual(recorded, false)

        // Cached failure -> skips probe and returns .ssh immediately
        let cachedFailure = RemoteTmuxService.resolveTransport(
            preference: .auto,
            etPath: "/opt/homebrew/bin/et",
            cachedSupport: false,
            probe: { probeCount += 1; return true },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(cachedFailure, .ssh)
        XCTAssertEqual(probeCount, 2)

        // Missing local et binary -> falls back to .ssh without probing or poisoning cache
        recorded = nil
        let missingBinary = RemoteTmuxService.resolveTransport(
            preference: .auto,
            etPath: nil,
            cachedSupport: nil,
            probe: { probeCount += 1; return true },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(missingBinary, .ssh)
        XCTAssertEqual(probeCount, 2)
        XCTAssertNil(recorded)

        // Explicit .ssh override never probes
        let forcedSSH = RemoteTmuxService.resolveTransport(
            preference: .ssh,
            etPath: "/opt/homebrew/bin/et",
            cachedSupport: true,
            probe: { probeCount += 1; return true },
            recordResult: { recorded = $0 }
        )
        XCTAssertEqual(forcedSSH, .ssh)
        XCTAssertEqual(probeCount, 2)
    }

    func testBuildAttachCommandForETWithSSHFallback() {
        let etWithFallback = RemoteTmuxService.buildAttachCommand(
            host: "a24",
            session: "pnw",
            createIfMissing: false,
            transport: .et,
            etPath: "/opt/homebrew/bin/et",
            fallbackToSSH: true
        )
        XCTAssertTrue(etWithFallback.hasPrefix("'/opt/homebrew/bin/et' --command "))
        XCTAssertTrue(etWithFallback.contains("tmux attach-session -t"))
        XCTAssertTrue(etWithFallback.contains("=pnw"))
        XCTAssertTrue(etWithFallback.contains(" || /usr/bin/ssh -t "))

        let etOnly = RemoteTmuxService.buildAttachCommand(
            host: "a24",
            session: "pnw",
            createIfMissing: false,
            transport: .et,
            etPath: "/opt/homebrew/bin/et",
            fallbackToSSH: false
        )
        XCTAssertTrue(etOnly.hasPrefix("'/opt/homebrew/bin/et' --command "))
        XCTAssertFalse(etOnly.contains(" || /usr/bin/ssh"))

        // Probe output check
        XCTAssertTrue(RemoteTmuxService.probeOutputIndicatesSuccess("banner\n__SPACEMAN_ET_OK__\nlogout", exitCode: 0))
        XCTAssertFalse(RemoteTmuxService.probeOutputIndicatesSuccess("Connection refused", exitCode: 1))
        XCTAssertFalse(RemoteTmuxService.probeOutputIndicatesSuccess("no marker", exitCode: 0))
    }

    func testPerHostETCachePersistenceAndRetryClear() throws {
        let suiteName = "RemoteTmuxTests-ETCache-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertNil(RemoteTmuxService.cachedETSupport(for: "p26", defaults: defaults))
        RemoteTmuxService.setCachedETSupport(true, for: "p26", defaults: defaults)
        RemoteTmuxService.setCachedETSupport(false, for: "legacy-box", defaults: defaults)

        XCTAssertEqual(RemoteTmuxService.cachedETSupport(for: "p26", defaults: defaults), true)
        XCTAssertEqual(RemoteTmuxService.cachedETSupport(for: "legacy-box", defaults: defaults), false)

        RemoteTmuxService.setCachedETSupport(nil, for: "legacy-box", defaults: defaults)
        XCTAssertNil(RemoteTmuxService.cachedETSupport(for: "legacy-box", defaults: defaults))
        XCTAssertEqual(RemoteTmuxService.cachedETSupport(for: "p26", defaults: defaults), true)
    }
}
