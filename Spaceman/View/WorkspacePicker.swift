//
//  WorkspacePicker.swift
//  Spaceman
//
//  Frameless frosted workspace overview & move-window picker with hybrid
//  ScreenCaptureKit thumbnails + live per-space window schematics.
//

import AppKit
import Carbon

// MARK: - Adaptive Palette

private struct PickerPalette {
    let isDark: Bool
    let panelBorder: NSColor
    let divider: NSColor
    let cardFill: NSColor
    let cardSelectedFill: NSColor
    let cardBorder: NSColor
    let canvasTop: NSColor
    let canvasBottom: NSColor
    let canvasBorder: NSColor
    let schematicFill: NSColor
    let schematicTitleBar: NSColor
    let schematicBorder: NSColor
    let emptyLabel: NSColor
    let badgeFill: NSColor
    let badgeText: NSColor

    static func current(for appearance: NSAppearance) -> PickerPalette {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return PickerPalette(
                isDark: true,
                panelBorder: NSColor.white.withAlphaComponent(0.14),
                divider: NSColor.white.withAlphaComponent(0.10),
                cardFill: NSColor(white: 1.0, alpha: 0.07),
                cardSelectedFill: NSColor.controlAccentColor.withAlphaComponent(0.16),
                cardBorder: NSColor.white.withAlphaComponent(0.12),
                canvasTop: NSColor(srgbRed: 0.11, green: 0.13, blue: 0.17, alpha: 1.0),
                canvasBottom: NSColor(srgbRed: 0.15, green: 0.17, blue: 0.23, alpha: 1.0),
                canvasBorder: NSColor.white.withAlphaComponent(0.10),
                schematicFill: NSColor(srgbRed: 0.23, green: 0.26, blue: 0.33, alpha: 0.96),
                schematicTitleBar: NSColor(white: 1.0, alpha: 0.08),
                schematicBorder: NSColor.white.withAlphaComponent(0.20),
                emptyLabel: NSColor.white.withAlphaComponent(0.36),
                badgeFill: NSColor.black.withAlphaComponent(0.62),
                badgeText: NSColor.white)
        }
        let accentWash = NSColor.controlAccentColor.blended(withFraction: 0.90, of: .white)
            ?? NSColor.white
        return PickerPalette(
            isDark: false,
            panelBorder: NSColor.black.withAlphaComponent(0.12),
            divider: NSColor.black.withAlphaComponent(0.08),
            cardFill: NSColor.white.withAlphaComponent(0.86),
            cardSelectedFill: accentWash.withAlphaComponent(0.95),
            cardBorder: NSColor.black.withAlphaComponent(0.09),
            canvasTop: NSColor(srgbRed: 0.84, green: 0.87, blue: 0.93, alpha: 1.0),
            canvasBottom: NSColor(srgbRed: 0.77, green: 0.82, blue: 0.90, alpha: 1.0),
            canvasBorder: NSColor.black.withAlphaComponent(0.08),
            schematicFill: NSColor.white.withAlphaComponent(0.96),
            schematicTitleBar: NSColor.black.withAlphaComponent(0.05),
            schematicBorder: NSColor.black.withAlphaComponent(0.14),
            emptyLabel: NSColor(srgbRed: 0.34, green: 0.40, blue: 0.50, alpha: 0.85),
            badgeFill: NSColor(srgbRed: 0.15, green: 0.18, blue: 0.24, alpha: 0.78),
            badgeText: NSColor.white)
    }
}

// MARK: - Workspace Tile

private final class WorkspaceTile: NSButton {
    var selected = false { didSet { needsDisplay = true } }
    var isCurrentSpace = false
    var isDisabledTarget = false
    var spaceBadge = ""
    var displayBadge: String?
    var spaceColor: NSColor?
    var previewImage: NSImage?
    var windows: [WorkspaceWindow] = []
    var appIcons: [pid_t: NSImage] = [:]

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let palette = PickerPalette.current(for: effectiveAppearance)
        let contentAlpha: CGFloat = isDisabledTarget ? 0.48 : 1.0
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 10, yRadius: 10)
        (selected ? palette.cardSelectedFill : palette.cardFill).setFill()
        card.fill()

        if selected {
            NSColor.controlAccentColor.setStroke()
            card.lineWidth = 2.5
        } else {
            palette.cardBorder.setStroke()
            card.lineWidth = 1
        }
        card.stroke()

        let inset = bounds.insetBy(dx: 8, dy: 8)
        let footerHeight: CGFloat = 22
        let previewRect = NSRect(
            x: inset.minX, y: inset.minY,
            width: inset.width, height: max(20, inset.height - footerHeight - 6))
        let footerRect = NSRect(
            x: inset.minX, y: previewRect.maxY + 6,
            width: inset.width, height: footerHeight)

        drawPreview(in: previewRect, palette: palette, alpha: contentAlpha)
        drawBadges(in: previewRect, palette: palette, alpha: contentAlpha)
        drawFooter(in: footerRect, alpha: contentAlpha)
    }

    private func drawPreview(in rect: NSRect, palette: PickerPalette, alpha: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let clip = NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7)
        clip.addClip()

        let topColor = spaceColor?.blended(
            withFraction: palette.isDark ? 0.78 : 0.76, of: palette.canvasTop) ?? palette.canvasTop
        let bottomColor = spaceColor?.blended(
            withFraction: palette.isDark ? 0.72 : 0.70, of: palette.canvasBottom) ?? palette.canvasBottom
        if let gradient = NSGradient(starting: topColor, ending: bottomColor) {
            gradient.draw(in: rect, angle: 90)
        } else {
            topColor.setFill()
            rect.fill()
        }

        if let previewImage, previewImage.size.width > 0, previewImage.size.height > 0 {
            let scale = max(rect.width / previewImage.size.width, rect.height / previewImage.size.height)
            let drawW = previewImage.size.width * scale
            let drawH = previewImage.size.height * scale
            let drawRect = NSRect(
                x: rect.midX - drawW / 2, y: rect.midY - drawH / 2,
                width: drawW, height: drawH)
            previewImage.draw(
                in: drawRect, from: .zero, operation: .sourceOver,
                fraction: alpha, respectFlipped: true, hints: nil)
        } else {
            drawSchematic(in: rect, palette: palette, alpha: alpha)
        }

        palette.canvasBorder.setStroke()
        clip.lineWidth = 1
        clip.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawSchematic(in rect: NSRect, palette: PickerPalette, alpha: CGFloat) {
        if windows.isEmpty {
            let label = String(localized: "Empty")
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: palette.emptyLabel.withAlphaComponent(alpha)
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            let point = NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2)
            (label as NSString).draw(at: point, withAttributes: attrs)
            return
        }

        let inner = rect.insetBy(dx: 5, dy: 5)
        let ordered = windows.sorted { $0.zIndex > $1.zIndex }.suffix(10)
        for win in ordered {
            let rawX = inner.minX + win.normalizedFrame.minX * inner.width
            let rawY = inner.minY + win.normalizedFrame.minY * inner.height
            let width = max(20, win.normalizedFrame.width * inner.width)
            let height = max(16, win.normalizedFrame.height * inner.height)
            let x = min(rawX, max(inner.minX, inner.maxX - width))
            let y = min(rawY, max(inner.minY, inner.maxY - height))
            let winRect = NSRect(x: x, y: y, width: min(width, inner.width), height: min(height, inner.height))

            let path = NSBezierPath(roundedRect: winRect, xRadius: 4, yRadius: 4)
            palette.schematicFill.withAlphaComponent(alpha).setFill()
            path.fill()

            NSGraphicsContext.saveGraphicsState()
            path.addClip()
            let titleBar = NSRect(x: winRect.minX, y: winRect.minY, width: winRect.width, height: 4)
            palette.schematicTitleBar.withAlphaComponent(alpha).setFill()
            titleBar.fill()
            NSGraphicsContext.restoreGraphicsState()

            palette.schematicBorder.withAlphaComponent(alpha).setStroke()
            path.lineWidth = 0.9
            path.stroke()

            if let icon = appIcons[win.ownerPID], winRect.width >= 20, winRect.height >= 16 {
                let iconSize = min(24, min(winRect.width, winRect.height - 4) * 0.62)
                let iconRect = NSRect(
                    x: winRect.midX - iconSize / 2, y: winRect.midY - iconSize / 2 + 1.5,
                    width: iconSize, height: iconSize)
                icon.draw(
                    in: iconRect, from: .zero, operation: .sourceOver,
                    fraction: 0.95 * alpha, respectFlipped: true, hints: nil)
            }
        }
    }

    private func drawBadges(in rect: NSRect, palette: PickerPalette, alpha: CGFloat) {
        let pad: CGFloat = 6
        if !spaceBadge.isEmpty {
            let pillFill = (spaceColor ?? palette.badgeFill).withAlphaComponent(0.92 * alpha)
            let textColor = spaceColor?.contrastingTextColor(withAlpha: 0.92, over: .windowBackgroundColor)
                ?? palette.badgeText
            drawPill(
                text: spaceBadge, origin: NSPoint(x: rect.minX + pad, y: rect.minY + pad),
                fill: pillFill, textColor: textColor.withAlphaComponent(alpha))
        }

        var rightEdge = rect.maxX - pad
        if isCurrentSpace {
            let currentText = String(localized: "Current")
            let width = measurePillWidth(text: currentText)
            rightEdge -= width
            drawPill(
                text: currentText, origin: NSPoint(x: rightEdge, y: rect.minY + pad),
                fill: NSColor.controlAccentColor.withAlphaComponent(0.95 * alpha),
                textColor: NSColor.white.withAlphaComponent(alpha))
            rightEdge -= 4
        }
        if let displayBadge {
            let width = measurePillWidth(text: displayBadge)
            rightEdge -= width
            drawPill(
                text: displayBadge, origin: NSPoint(x: rightEdge, y: rect.minY + pad),
                fill: palette.badgeFill.withAlphaComponent(0.85 * alpha),
                textColor: palette.badgeText.withAlphaComponent(alpha))
        }
    }

    private func drawFooter(in rect: NSRect, alpha: CGFloat) {
        let apps = WorkspaceWindowInventory.distinctApps(for: windows)
        let maxIcons = 4
        let shownApps = apps.prefix(maxIcons)
        let overflow = max(0, apps.count - maxIcons)
        let iconSize: CGFloat = 15
        let iconSpacing: CGFloat = 2
        var iconsWidth: CGFloat = shownApps.isEmpty
            ? 0
            : CGFloat(shownApps.count) * iconSize + CGFloat(shownApps.count - 1) * iconSpacing
        let overflowText = overflow > 0 ? "+\(overflow)" : ""
        let overflowAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor.withAlphaComponent(alpha)
        ]
        let overflowWidth: CGFloat = overflow > 0
            ? (overflowText as NSString).size(withAttributes: overflowAttrs).width + 3
            : 0
        iconsWidth += overflowWidth

        let titleWidth = max(40, rect.width - iconsWidth - (iconsWidth > 0 ? 6 : 0))
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byTruncatingTail
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: isCurrentSpace ? .semibold : .medium),
            .foregroundColor: NSColor.labelColor.withAlphaComponent(alpha),
            .paragraphStyle: paragraph
        ]
        let titleRect = NSRect(x: rect.minX, y: rect.minY + 3, width: titleWidth, height: 18)
        (title as NSString).draw(in: titleRect, withAttributes: titleAttrs)

        var cursorX = rect.maxX - iconsWidth
        let iconY = rect.minY + (rect.height - iconSize) / 2
        for app in shownApps {
            if let icon = appIcons[app.ownerPID] {
                let iconRect = NSRect(x: cursorX, y: iconY, width: iconSize, height: iconSize)
                icon.draw(
                    in: iconRect, from: .zero, operation: .sourceOver,
                    fraction: alpha, respectFlipped: true, hints: nil)
            }
            cursorX += iconSize + iconSpacing
        }
        if overflow > 0 {
            let textSize = (overflowText as NSString).size(withAttributes: overflowAttrs)
            let point = NSPoint(x: cursorX + 1, y: rect.midY - textSize.height / 2)
            (overflowText as NSString).draw(at: point, withAttributes: overflowAttrs)
        }
    }

    private func pillAttributes(textColor: NSColor) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold),
            .foregroundColor: textColor
        ]
    }

    private func measurePillWidth(text: String) -> CGFloat {
        let size = (text as NSString).size(withAttributes: pillAttributes(textColor: .white))
        return max(19, ceil(size.width) + 11)
    }

    private func drawPill(text: String, origin: NSPoint, fill: NSColor, textColor: NSColor) {
        let attrs = pillAttributes(textColor: textColor)
        let size = (text as NSString).size(withAttributes: attrs)
        let width = max(19, ceil(size.width) + 11)
        let height: CGFloat = 17
        let pillRect = NSRect(x: origin.x, y: origin.y, width: width, height: height)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: height / 2, yRadius: height / 2)
        fill.setFill()
        path.fill()
        let textOrigin = NSPoint(
            x: pillRect.midX - size.width / 2,
            y: pillRect.midY - size.height / 2)
        (text as NSString).draw(at: textOrigin, withAttributes: attrs)
    }
}

private final class WorkspaceGrid: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Workspace Picker Overlay

final class WorkspacePicker: NSPanel, NSSearchFieldDelegate, NSWindowDelegate {
    private static let digitKeyCodes: [UInt16: Int] = [
        UInt16(kVK_ANSI_1): 1, UInt16(kVK_ANSI_2): 2, UInt16(kVK_ANSI_3): 3,
        UInt16(kVK_ANSI_4): 4, UInt16(kVK_ANSI_5): 5, UInt16(kVK_ANSI_6): 6,
        UInt16(kVK_ANSI_7): 7, UInt16(kVK_ANSI_8): 8, UInt16(kVK_ANSI_9): 9
    ]

    private let effectView = NSVisualEffectView()
    private let search = NSSearchField()
    private let modeControl = NSSegmentedControl()
    private let permissionButton = NSButton()
    private let targetBanner = NSStackView()
    private let targetIconView = NSImageView()
    private let targetLabel = NSTextField(labelWithString: "")
    private let accessibilityButton = NSButton()
    private let scroll = NSScrollView()
    private let grid = WorkspaceGrid()
    private let empty = NSTextField(labelWithString: String(localized: "No matching workspaces"))
    private let footerDivider = NSBox()
    private let footerHint = NSTextField(labelWithString: "")

    private var captureAllowed = CGPreflightScreenCaptureAccess()
    private let previews: WorkspacePreviews
    private let snapshot: WorkspaceSnapshot
    private let captureResult: WindowMover.CaptureResult
    private var capturedWindow: WindowMover.MovableWindow? { captureResult.window }
    private var model: WorkspacePickerModel
    private let displayIndexMap: [String: Int]
    private var tiles: [WorkspaceTile] = []
    private let tileSize: NSSize
    private let gap: CGFloat = 12
    private let onAction: (WorkspacePickerModel.Action) -> Void
    var onClose: (() -> Void)?
    private var isClosing = false
    private var keyMonitor: Any?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(
        spaces: [Space],
        previews: WorkspacePreviews,
        snapshot: WorkspaceSnapshot,
        captureResult: WindowMover.CaptureResult,
        initialMode: WorkspacePickerModel.Mode,
        screen: NSScreen?,
        onAction: @escaping (WorkspacePickerModel.Action) -> Void
    ) {
        self.previews = previews
        self.snapshot = snapshot
        self.captureResult = captureResult
        self.onAction = onAction

        var displayIndices: [String: Int] = [:]
        var nextDisplay = 1
        for space in spaces where displayIndices[space.displayID] == nil {
            displayIndices[space.displayID] = nextDisplay
            nextDisplay += 1
        }
        self.displayIndexMap = displayIndices

        let available = (screen ?? NSScreen.main)?.visibleFrame.size ?? NSSize(width: 1280, height: 800)
        let maxWidth = max(380, available.width - 80)
        let preferredColumns = Int(ceil(sqrt(Double(max(1, spaces.count)) * 1.35)))
        let columns = max(1, min(max(1, spaces.count), preferredColumns, Int(maxWidth / 195)))
        let rows = max(1, (spaces.count + columns - 1) / columns)
        let maxHeight = max(250, available.height - 100)
        let chromeHeight: CGFloat = 140
        let tileWidth = min(248, (maxWidth - 44 - CGFloat(columns - 1) * gap) / CGFloat(columns))
        let heightBudget = (maxHeight - chromeHeight - CGFloat(rows - 1) * gap) / CGFloat(rows)
        self.tileSize = NSSize(width: tileWidth, height: max(116, min(170, heightBudget)))

        self.model = WorkspacePickerModel(
            spaces: spaces,
            windowsBySpaceID: snapshot.windowsBySpaceID,
            sourceSpaceID: captureResult.window?.sourceSpaceID,
            canMoveWindow: captureResult.window != nil,
            initialMode: initialMode,
            columns: columns)

        let width = max(480, CGFloat(columns) * (tileWidth + gap) - gap + 36)
        let height = min(maxHeight, CGFloat(rows) * (tileSize.height + gap) - gap + chromeHeight)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)

        configureWindow()
        buildUI()
        rebuildTiles()
        updateModeUI()
        installKeyMonitor()
    }

    deinit {
        removeKeyMonitor()
    }

    // MARK: - Window & UI setup

    private func configureWindow() {
        isFloatingPanel = true
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        delegate = self
    }

    private func buildUI() {
        let palette = PickerPalette.current(for: effectiveAppearance)
        effectView.material = .popover
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 16
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 1
        effectView.layer?.borderColor = palette.panelBorder.cgColor
        contentView = effectView

        search.placeholderString = String(localized: "Filter workspaces or apps…")
        search.delegate = self
        search.focusRingType = .none
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)

        modeControl.segmentCount = 2
        modeControl.setLabel(String(localized: "Switch"), forSegment: 0)
        modeControl.setLabel(String(localized: "Move"), forSegment: 1)
        modeControl.segmentStyle = .rounded
        modeControl.trackingMode = .selectOne
        modeControl.target = self
        modeControl.action = #selector(modeControlChanged)
        modeControl.setEnabled(capturedWindow != nil, forSegment: 1)

        permissionButton.title = String(localized: "Screenshots…")
        permissionButton.bezelStyle = .rounded
        permissionButton.controlSize = .small
        permissionButton.target = self
        permissionButton.action = #selector(enableCapture)

        let header = NSStackView(views: [search, modeControl, permissionButton])
        header.orientation = .horizontal
        header.spacing = 8
        header.alignment = .centerY

        targetIconView.imageScaling = .scaleProportionallyUpOrDown
        targetIconView.translatesAutoresizingMaskIntoConstraints = false
        targetLabel.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        targetLabel.lineBreakMode = .byTruncatingMiddle

        accessibilityButton.title = String(localized: "Grant Accessibility…")
        accessibilityButton.bezelStyle = .rounded
        accessibilityButton.controlSize = .small
        accessibilityButton.target = self
        accessibilityButton.action = #selector(grantAccessibility)

        targetBanner.orientation = .horizontal
        targetBanner.spacing = 6
        targetBanner.alignment = .centerY
        targetBanner.addArrangedSubview(targetIconView)
        targetBanner.addArrangedSubview(targetLabel)
        targetBanner.addArrangedSubview(accessibilityButton)

        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false

        empty.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        empty.textColor = .secondaryLabelColor

        footerDivider.boxType = .separator
        footerDivider.borderColor = palette.divider

        footerHint.font = NSFont.systemFont(ofSize: 11, weight: .regular)
        footerHint.textColor = .secondaryLabelColor
        footerHint.alignment = .center
        footerHint.lineBreakMode = .byTruncatingTail

        for view in [header, targetBanner, scroll, empty, footerDivider, footerHint] {
            effectView.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }

        NSLayoutConstraint.activate([
            targetIconView.widthAnchor.constraint(equalToConstant: 16),
            targetIconView.heightAnchor.constraint(equalToConstant: 16),
            header.topAnchor.constraint(equalTo: effectView.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -16),
            targetBanner.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 8),
            targetBanner.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 2),
            targetBanner.trailingAnchor.constraint(lessThanOrEqualTo: header.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: targetBanner.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -10),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            footerDivider.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: 12),
            footerDivider.trailingAnchor.constraint(equalTo: effectView.trailingAnchor, constant: -12),
            footerDivider.bottomAnchor.constraint(equalTo: footerHint.topAnchor, constant: -7),
            footerHint.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            footerHint.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            footerHint.bottomAnchor.constraint(equalTo: effectView.bottomAnchor, constant: -9)
        ])

        initialFirstResponder = search
    }

    func presentCentered(on screen: NSScreen?) {
        let targetScreen = screen ?? NSScreen.main
        if let visible = targetScreen?.visibleFrame {
            let origin = NSPoint(
                x: visible.midX - frame.width / 2,
                y: visible.midY - frame.height / 2)
            setFrameOrigin(origin)
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(search)
    }

    override func close() {
        guard !isClosing else { return }
        isClosing = true
        removeKeyMonitor()
        super.close()
        onClose?()
        onClose = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        close()
    }

    // MARK: - Data & rendering

    func controlTextDidChange(_ notification: Notification) {
        model.setQuery(search.stringValue)
        rebuildTiles()
    }

    private func rebuildTiles() {
        tiles.forEach { $0.removeFromSuperview() }
        let multiDisplay = displayIndexMap.count > 1
        let cols = model.columns
        tiles = model.matches.enumerated().map { index, space in
            let origin = NSPoint(
                x: CGFloat(index % cols) * (tileSize.width + gap),
                y: CGFloat(index / cols) * (tileSize.height + gap))
            let tile = WorkspaceTile(frame: NSRect(origin: origin, size: tileSize))
            tile.isBordered = false
            tile.title = WorkspaceWindowInventory.displayTitle(for: space)
            tile.setAccessibilityLabel(tile.title)
            tile.spaceBadge = space.spaceLabel
            tile.displayBadge = multiDisplay ? displayIndexMap[space.displayID].map { "D\($0)" } : nil
            tile.spaceColor = space.colorHex.flatMap(NSColor.fromHex)
            tile.isCurrentSpace = space.isCurrentSpace
            tile.isDisabledTarget = model.mode == .moveWindow && model.isSourceSpace(space)
            tile.windows = snapshot.windows(for: space.spaceID)
            tile.appIcons = snapshot.appIcons
            tile.tag = index
            tile.target = self
            tile.action = #selector(clickTile(_:))
            tile.selected = index == model.selectedIndex
            grid.addSubview(tile)
            return tile
        }
        let rows = (model.matches.count + cols - 1) / cols
        grid.setFrameSize(NSSize(
            width: CGFloat(cols) * (tileSize.width + gap) - gap,
            height: max(0, CGFloat(rows) * (tileSize.height + gap) - gap)))
        empty.isHidden = !model.matches.isEmpty
        updatePreview()
        scrollSelectedVisible()
    }

    func updatePreview() {
        if #available(macOS 14.0, *) {
            permissionButton.isHidden = captureAllowed
        } else {
            permissionButton.isHidden = true
        }
        for (tile, space) in zip(tiles, model.matches) {
            tile.previewImage = captureAllowed ? previews.images[space.spaceID] : nil
            let apps = WorkspaceWindowInventory.distinctApps(for: tile.windows)
            let appList = apps.map(\.appName).joined(separator: ", ")
            tile.toolTip = appList.isEmpty ? tile.title : "\(tile.title) — \(appList)"
            tile.needsDisplay = true
        }
    }

    private func updateModeUI() {
        modeControl.selectedSegment = model.mode == .browse ? 0 : 1
        accessibilityButton.isHidden = true

        switch captureResult {
        case .captured(let window):
            targetIconView.image = window.appIcon
            targetIconView.isHidden = window.appIcon == nil
            if model.mode == .moveWindow {
                targetLabel.stringValue = String(localized: "Move \"\(window.displayLabel)\" to…")
                targetLabel.textColor = .labelColor
            } else {
                targetLabel.stringValue = String(localized: "Active window: \(window.displayLabel)")
                targetLabel.textColor = .secondaryLabelColor
            }
        case .accessibilityMissing:
            targetIconView.isHidden = true
            accessibilityButton.isHidden = false
            targetLabel.stringValue = String(
                localized: "Accessibility permission needed to move windows")
            targetLabel.textColor = .systemOrange
        case .fullScreen(let appName):
            targetIconView.isHidden = true
            targetLabel.stringValue = String(
                localized: "\(appName) is fullscreen — exit fullscreen to move")
            targetLabel.textColor = .secondaryLabelColor
        case .noWindow:
            targetIconView.isHidden = true
            if model.mode == .moveWindow {
                targetLabel.stringValue = String(localized: "No movable window focused")
                targetLabel.textColor = .systemOrange
            } else {
                targetLabel.stringValue = String(localized: "Select a workspace to switch")
                targetLabel.textColor = .secondaryLabelColor
            }
        }

        if model.mode == .browse {
            let withMoveHint = String(
                localized: "↩ Switch · ⇧↩ Move (stay) · ⌥⇧↩ Move & follow · 1–9 · ⌘M Mode · Esc")
            let switchOnlyHint = String(
                localized: "↩ Switch · 1–9 Quick · ↑↓←→ Navigate · Esc Close")
            footerHint.stringValue = capturedWindow != nil ? withMoveHint : switchOnlyHint
        } else {
            footerHint.stringValue = String(
                localized: "↩ Move (stay) · ⇧↩ Move & follow · 1–9 Quick · ⌘M Switch mode · Esc Close")
        }

        for (index, tile) in tiles.enumerated() where model.matches.indices.contains(index) {
            tile.isDisabledTarget = model.mode == .moveWindow && model.isSourceSpace(model.matches[index])
            tile.selected = index == model.selectedIndex
            tile.needsDisplay = true
        }
        scrollSelectedVisible()
    }

    private func syncSelectionVisuals() {
        for (index, tile) in tiles.enumerated() {
            tile.selected = index == model.selectedIndex
        }
        scrollSelectedVisible()
    }

    private func scrollSelectedVisible() {
        guard tiles.indices.contains(model.selectedIndex) else { return }
        tiles[model.selectedIndex].scrollToVisible(tiles[model.selectedIndex].bounds)
    }

    // MARK: - Actions & input handling

    @objc private func modeControlChanged() {
        let desired: WorkspacePickerModel.Mode = modeControl.selectedSegment == 1 ? .moveWindow : .browse
        model.setMode(desired)
        updateModeUI()
    }

    @objc private func grantAccessibility() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) {
            NSWorkspace.shared.open(url)
        }
        close()
    }

    @objc private func enableCapture() {
        if CGRequestScreenCaptureAccess() {
            captureAllowed = true
            previews.refreshCurrentSpaces(model.spaces)
            updatePreview()
        } else if let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        ) {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func clickTile(_ sender: NSButton) {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        dispatchAction(at: sender.tag, shift: flags.contains(.shift), option: flags.contains(.option))
    }

    private func dispatchAction(at index: Int, shift: Bool, option: Bool) {
        guard let action = model.resolveAction(at: index, shift: shift, option: option) else {
            NSSound.beep()
            return
        }
        execute(action)
    }

    private func execute(_ action: WorkspacePickerModel.Action) {
        close()
        onAction(action)
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    /// Returns true if the event was handled and should be consumed.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "m" {
            if capturedWindow != nil || model.mode == .moveWindow {
                model.toggleMode()
                updateModeUI()
            } else {
                NSSound.beep()
            }
            return true
        }

        if model.isQueryEmpty,
           !flags.contains(.command), !flags.contains(.control),
           let digit = Self.digitKeyCodes[event.keyCode] {
            if let action = model.resolveDigitPick(
                digit, shift: flags.contains(.shift), option: flags.contains(.option)) {
                execute(action)
            } else {
                NSSound.beep()
            }
            return true
        }

        return false
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        switch command {
        case #selector(NSResponder.insertNewline(_:)),
             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            dispatchAction(at: model.selectedIndex, shift: flags.contains(.shift), option: flags.contains(.option))
        case #selector(NSResponder.cancelOperation(_:)):
            close()
        case #selector(NSResponder.moveDown(_:)):
            model.moveSelection(.down)
            syncSelectionVisuals()
        case #selector(NSResponder.moveUp(_:)):
            model.moveSelection(.up)
            syncSelectionVisuals()
        case #selector(NSResponder.moveLeft(_:)) where model.isQueryEmpty || flags.contains(.option):
            model.moveSelection(.left)
            syncSelectionVisuals()
        case #selector(NSResponder.moveRight(_:)) where model.isQueryEmpty || flags.contains(.option):
            model.moveSelection(.right)
            syncSelectionVisuals()
        case #selector(NSResponder.insertTab(_:)):
            model.moveSelection(.next)
            syncSelectionVisuals()
        case #selector(NSResponder.insertBacktab(_:)):
            model.moveSelection(.previous)
            syncSelectionVisuals()
        default:
            return false
        }
        return true
    }
}
