import AppKit
import ScreenCaptureKit

/// Owned and accessed on the main thread. Each display has at most one pending, one-shot capture.
final class WorkspacePreviews {
    private(set) var images: [String: NSImage] = [:]
    private var pending: [String: Task<Void, Never>] = [:]
    private var visible: [String: String] = [:]
    var didChange: (() -> Void)?

    func update(spaces: [Space], trigger: SpaceUpdateTrigger) {
        guard #available(macOS 14.0, *), trigger != .autoRefresh else { return }
        let reset = trigger == .topologyChange || trigger == .sessionActive
        let allowed = CGPreflightScreenCaptureAccess()
        if reset || !allowed {
            pending.values.forEach { $0.cancel() }
            pending.removeAll()
            visible.removeAll()
            images.removeAll()
            didChange?()
        }
        guard allowed else { return }
        let ids = Set(spaces.map(\.spaceID))
        images = images.filter { ids.contains($0.key) }
        let current = spaces.filter { $0.isCurrentSpace && !$0.isFullScreen }
        let displays = Set(current.map(\.displayID))
        for display in visible.keys.filter({ !displays.contains($0) }) {
            pending.removeValue(forKey: display)?.cancel()
            visible.removeValue(forKey: display)
        }
        for space in current where visible[space.displayID] != space.spaceID {
            let display = space.displayID
            visible[display] = space.spaceID
            scheduleCapture(for: space, delayNanoseconds: 650_000_000)
        }
    }

    /// Capture currently visible desktop(s) immediately so the picker shows fresh thumbnails.
    func refreshCurrentSpaces(_ spaces: [Space]) {
        guard #available(macOS 14.0, *), CGPreflightScreenCaptureAccess() else { return }
        let current = spaces.filter { $0.isCurrentSpace && !$0.isFullScreen }
        for space in current {
            visible[space.displayID] = space.spaceID
            scheduleCapture(for: space, delayNanoseconds: 0)
        }
    }

    /// Drop cached thumbnails for spaces whose window layout just changed (e.g. after a move).
    func invalidate(spaceIDs: Set<String>) {
        var changed = false
        for spaceID in spaceIDs {
            if images.removeValue(forKey: spaceID) != nil {
                changed = true
            }
        }
        for (display, activeSpaceID) in visible where spaceIDs.contains(activeSpaceID) {
            pending.removeValue(forKey: display)?.cancel()
            visible.removeValue(forKey: display)
        }
        if changed {
            didChange?()
        }
    }

    @available(macOS 14.0, *)
    private func scheduleCapture(for space: Space, delayNanoseconds: UInt64) {
        let display = space.displayID
        pending[display]?.cancel()
        pending[display] = Task { @MainActor [weak self] in
            do {
                if delayNanoseconds > 0 {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                }
                guard let image = try await Self.capture(space) else { return }
                try Task.checkCancellation()
                guard self?.visible[display] == space.spaceID, Self.isCurrent(space) else { return }
                self?.images[space.spaceID] = NSImage(cgImage: image, size: .zero)
                self?.didChange?()
            } catch { /* Cancellation or unavailable display: keep the last successful image. */ }
        }
    }

    // Space notifications can arrive while ScreenCaptureKit is preparing a screenshot.
    private static func isCurrent(_ space: Space) -> Bool {
        let connection = _CGSDefaultConnection()
        let displays = CGSCopyManagedDisplaySpaces(connection)?.takeRetainedValue() as? [[String: Any]]
        let display = displays?.first { $0["Display Identifier"] as? String == space.displayID }
        let current = display?["Current Space"] as? [String: Any]
        return (current?["ManagedSpaceID"] as? NSNumber)?.stringValue == space.spaceID
    }

    @available(macOS 14.0, *)
    private static func capture(_ space: Space) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displayID: CGDirectDisplayID
        if space.displayID == "Main" {
            displayID = CGMainDisplayID()
        } else {
            guard let uuid = CFUUIDCreateFromString(nil, space.displayID as CFString) else { return nil }
            displayID = CGDisplayGetDisplayIDFromUUID(uuid)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }),
              display.width > 0, display.height > 0, isCurrent(space) else { return nil }
        try Task.checkCancellation()
        let ownApp = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: ownApp, exceptingWindows: [])
        let config = SCStreamConfiguration()
        let scale = min(1, 640 / Double(max(display.width, display.height)))
        config.width = max(1, Int(Double(display.width) * scale))
        config.height = max(1, Int(Double(display.height) * scale))
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}
