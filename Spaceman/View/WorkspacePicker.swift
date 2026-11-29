import AppKit

private final class WorkspaceTile: NSButton {
    var selected = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 8, yRadius: 8)
        NSColor.controlBackgroundColor.setFill()
        card.fill()
        (selected ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        card.lineWidth = selected ? 3 : 1
        card.stroke()

        let inset = bounds.insetBy(dx: 8, dy: 6)
        let captionHeight: CGFloat = 23
        let captionY = isFlipped ? inset.maxY - captionHeight : inset.minY
        let caption = NSRect(x: inset.minX, y: captionY, width: inset.width, height: captionHeight)
        let pictureY = isFlipped ? inset.minY : caption.maxY
        let picture = NSRect(x: inset.minX, y: pictureY, width: inset.width, height: inset.height - captionHeight)
        if let image, image.size.width > 0, image.size.height > 0 {
            let scale = min(picture.width / image.size.width, picture.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            let rect = NSRect(x: picture.midX - width / 2, y: picture.midY - height / 2, width: width, height: height)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        } else {
            let symbol = NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
            let rect = NSRect(x: picture.midX - 16, y: picture.midY - 12, width: 32, height: 24)
            symbol?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 0.45, respectFlipped: true, hints: nil)
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(in: caption, withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph
        ])
    }
}

private final class WorkspaceGrid: NSView {
    override var isFlipped: Bool { true }
}

final class WorkspacePicker: NSPanel, NSSearchFieldDelegate {
    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private let grid = WorkspaceGrid()
    private let empty = NSTextField(labelWithString: String(localized: "No matching workspaces"))
    private let permissionButton = NSButton()
    private var captureAllowed = CGPreflightScreenCaptureAccess()
    private let previews: WorkspacePreviews
    private let spaces: [Space]
    private var matches: [Space] = []
    private var tiles: [WorkspaceTile] = []
    private var selected = 0
    private let columns: Int
    private let tileSize: NSSize
    private let gap: CGFloat = 8
    private let choose: (Space) -> Void

    override var canBecomeKey: Bool { true }

    init(spaces: [Space], previews: WorkspacePreviews, choose: @escaping (Space) -> Void) {
        self.previews = previews
        self.spaces = spaces
        self.choose = choose
        let available = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1024, height: 768)
        let maxWidth = max(220, available.width - 64)
        let preferredColumns = Int(ceil(sqrt(Double(max(1, spaces.count)) * 1.35)))
        columns = max(1, min(max(1, spaces.count), preferredColumns, Int(maxWidth / 165)))
        let rows = max(1, (spaces.count + columns - 1) / columns)
        let maxHeight = max(180, available.height - 90)
        let tileWidth = min(232, (maxWidth - 44 - CGFloat(columns - 1) * gap) / CGFloat(columns))
        let heightBudget = (maxHeight - 92 - CGFloat(rows - 1) * gap) / CGFloat(rows)
        tileSize = NSSize(width: tileWidth, height: max(86, min(158, heightBudget)))
        let width = max(320, CGFloat(columns) * (tileWidth + gap) - gap + 44)
        let height = min(maxHeight, CGFloat(rows) * (tileSize.height + gap) - gap + 92)
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                   styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = String(localized: "Switch Workspace")
        level = .floating
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isReleasedWhenClosed = false
        search.placeholderString = String(localized: "Search workspaces")
        search.delegate = self
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        permissionButton.title = String(localized: "Enable screen capture…")
        permissionButton.bezelStyle = .rounded
        permissionButton.target = self
        permissionButton.action = #selector(enableCapture)
        let header = NSStackView(views: [search, permissionButton])
        header.orientation = .horizontal
        search.setContentHuggingPriority(.defaultLow, for: .horizontal)
        guard let content = contentView else { return }
        for view in [header, scroll, empty] {
            content.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            empty.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])
        initialFirstResponder = search
        updateMatches()
    }

    private func title(for space: Space) -> String {
        space.spaceName.isEmpty ? String(localized: "Desktop \(space.spaceNumber)") : space.spaceName
    }

    func controlTextDidChange(_ notification: Notification) { updateMatches() }

    private func updateMatches() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        matches = spaces.filter { query.isEmpty || title(for: $0).localizedCaseInsensitiveContains(query) }
        selected = 0
        tiles.forEach { $0.removeFromSuperview() }
        tiles = matches.enumerated().map { index, space in
            let origin = NSPoint(x: CGFloat(index % columns) * (tileSize.width + gap),
                                 y: CGFloat(index / columns) * (tileSize.height + gap))
            let tile = WorkspaceTile(frame: NSRect(origin: origin, size: tileSize))
            tile.title = title(for: space)
            tile.setAccessibilityLabel(tile.title)
            tile.tag = index
            tile.target = self
            tile.action = #selector(clickTile(_:))
            tile.selected = index == selected
            grid.addSubview(tile)
            return tile
        }
        let rows = (matches.count + columns - 1) / columns
        grid.setFrameSize(NSSize(width: CGFloat(columns) * (tileSize.width + gap) - gap,
                                 height: max(0, CGFloat(rows) * (tileSize.height + gap) - gap)))
        empty.isHidden = !matches.isEmpty
        updatePreview()
        tiles.first?.scrollToVisible(tiles.first?.bounds ?? .zero)
    }

    func updatePreview() {
        if #available(macOS 14.0, *) {
            permissionButton.isHidden = captureAllowed
        } else {
            permissionButton.isHidden = true
        }
        for (tile, space) in zip(tiles, matches) {
            tile.image = captureAllowed ? previews.images[space.spaceID] : nil
            tile.toolTip = tile.image == nil ? String(localized: "No saved preview") : String(localized: "Last seen")
            tile.needsDisplay = true
        }
    }

    @objc private func enableCapture() {
        if CGRequestScreenCaptureAccess() {
            captureAllowed = true
            previews.update(spaces: spaces, trigger: .userRefresh)
            updatePreview()
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func select(_ index: Int) {
        guard tiles.indices.contains(index) else { return }
        tiles[selected].selected = false
        selected = index
        tiles[index].selected = true
        tiles[index].scrollToVisible(tiles[index].bounds)
    }

    private func accept(_ index: Int) {
        guard matches.indices.contains(index) else { NSSound.beep(); return }
        close()
        choose(matches[index])
    }

    @objc private func clickTile(_ sender: NSButton) { accept(sender.tag) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline(_:)): accept(selected)
        case #selector(NSResponder.cancelOperation(_:)): close()
        case #selector(NSResponder.moveDown(_:)): select(selected + 1)
        case #selector(NSResponder.moveUp(_:)): select(selected - 1)
        case #selector(NSResponder.moveLeft(_:)) where search.stringValue.isEmpty: select(selected - 1)
        case #selector(NSResponder.moveRight(_:)) where search.stringValue.isEmpty: select(selected + 1)
        default: return false
        }
        return true
    }
}
