//
//  BulkRenameView.swift
//  Spaceman
//
//  Unified bulk workspace editor for renaming and color-coding all spaces at once.
//  Used both in the floating ⌃⌥⌘N panel and inline in Preferences → Spaces.
//

import Cocoa
import SwiftUI

struct BulkRenameView: View {
    @ObservedObject var model: BulkRenameModel
    let appIcons: [pid_t: NSImage]
    let isFloatingPanel: Bool
    var onSave: () -> Void
    var onCancel: (() -> Void)?

    @FocusState private var focusedSpaceID: String?
    @State private var openColorPopoverID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar

            if model.rows.isEmpty {
                emptyState
            } else if model.mode == .rows {
                rowsEditor
            } else {
                quickListEditor
            }

            Divider()
            footerBar
        }
        .padding(isFloatingPanel ? 16 : 0)
        .frame(minWidth: isFloatingPanel ? 520 : 440)
        .onAppear {
            if isFloatingPanel {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    focusedSpaceID = model.initialFocusSpaceID
                }
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 10) {
            if isFloatingPanel {
                Image(nsImage: NSImage(named: "AppIcon") ?? NSImage())
                    .resizable()
                    .frame(width: 22, height: 22)
            }
            Text(isFloatingPanel
                 ? String(localized: "Rename Workspaces")
                 : String(localized: "Spaces"))
                .font(.title3)
                .fontWeight(.semibold)

            Spacer()

            Picker("", selection: Binding(
                get: { model.mode },
                set: { model.switchMode(to: $0) }
            )) {
                Text("Rows").tag(BulkRenameModel.EditorMode.rows)
                Text("Quick List").tag(BulkRenameModel.EditorMode.quickList)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 156)

            presetsMenu
        }
    }

    private var presetsMenu: some View {
        Menu {
            Section("Apply Preset (Names + Colors)") {
                ForEach(BulkRenameModel.presets) { preset in
                    Button(preset.title) {
                        model.applyPreset(preset, includeColors: true)
                    }
                }
            }
            Section("Apply Preset (Names Only)") {
                ForEach(BulkRenameModel.presets) { preset in
                    Button(preset.title) {
                        model.applyPreset(preset, includeColors: false)
                    }
                }
            }
            Divider()
            Button("Clear All Names") {
                model.clearAllNames()
            }
            Button("Clear All Colors") {
                model.clearAllColors()
            }
            .disabled(!model.hasAnyColor)
            if model.hasChanges {
                Divider()
                Button("Revert Unsaved Changes") {
                    model.revertAll()
                }
            }
        } label: {
            Label("Presets", systemImage: "sparkles")
                .font(.callout)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: - Empty state

    private var emptyState: some View {
        Text("No spaces detected yet.")
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .center)
    }

    // MARK: - Rows editor

    private var rowsEditor: some View {
        let content = VStack(alignment: .leading, spacing: 6) {
            ForEach(model.displayGroups, id: \.displayIndex) { group in
                if model.hasMultipleDisplays {
                    Text("Display \(group.displayIndex)")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)
                        .padding(.top, group.displayIndex == 1 ? 0 : 6)
                        .padding(.leading, 4)
                }
                ForEach(group.rows) { row in
                    rowCard(for: row)
                }
            }
        }

        return Group {
            if model.rows.count > 7 || isFloatingPanel {
                ScrollView {
                    content
                        .padding(.vertical, 2)
                }
                .frame(maxHeight: isFloatingPanel ? 380 : 320)
            } else {
                content
            }
        }
    }

    private func rowCard(for row: BulkRenameModel.Row) -> some View {
        let isFocused = focusedSpaceID == row.id
        return HStack(spacing: 10) {
            spaceNumberBadge(for: row)

            TextField(
                row.placeholder,
                text: Binding(
                    get: { row.name },
                    set: { model.setName($0, for: row.id) }
                )
            )
            .textFieldStyle(.plain)
            .font(.system(size: 13.5, weight: .medium))
            .focused($focusedSpaceID, equals: row.id)
            .onSubmit {
                handleRowSubmit(for: row.id)
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 8)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor).opacity(isFocused ? 0.95 : 0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isFocused ? Color.accentColor : Color.primary.opacity(0.10),
                        lineWidth: isFocused ? 1.5 : 1)
            )

            runningAppsStrip(for: row)

            colorSwatchButton(for: row)

            Circle()
                .fill(row.isModified ? Color.accentColor : Color.clear)
                .frame(width: 6, height: 6)
                .help(row.isModified ? "Modified" : "")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(rowBackground(isFocused: isFocused, isCurrent: row.isCurrentSpace))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(
                    rowBorder(isFocused: isFocused, isCurrent: row.isCurrentSpace),
                    lineWidth: 1)
        )
    }

    private func spaceNumberBadge(for row: BulkRenameModel.Row) -> some View {
        let nsColor = row.colorHex.flatMap(NSColor.fromHex)
        let fillColor: Color = nsColor.map { Color(nsColor: $0) }
            ?? (row.isCurrentSpace ? Color.accentColor : Color.primary.opacity(0.10))
        let textColor: Color = nsColor.map { Color(nsColor: $0.contrastingTextColor) }
            ?? (row.isCurrentSpace ? .white : .primary)

        return ZStack(alignment: .topTrailing) {
            Text(row.spaceLabel)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundColor(textColor)
                .frame(width: 30, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(fillColor)
                )
            if row.isCurrentSpace {
                Circle()
                    .fill(Color.accentColor)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                    .frame(width: 8, height: 8)
                    .offset(x: 3, y: -3)
                    .help("Current workspace")
            }
        }
    }

    private func runningAppsStrip(for row: BulkRenameModel.Row) -> some View {
        let visibleApps = Array(row.runningApps.prefix(4))
        let tooltip = row.runningApps.map(\.appName).joined(separator: ", ")

        return HStack(spacing: 3) {
            if visibleApps.isEmpty {
                Text("Empty")
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.75))
            } else {
                ForEach(visibleApps, id: \.ownerPID) { app in
                    if let icon = appIcons[app.ownerPID] {
                        Image(nsImage: icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 16, height: 16)
                    }
                }
                if row.runningApps.count > visibleApps.count {
                    Text("+\(row.runningApps.count - visibleApps.count)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                }
            }
        }
        .frame(width: 86, alignment: .trailing)
        .help(tooltip.isEmpty ? "No open windows" : tooltip)
    }

    private func colorSwatchButton(for row: BulkRenameModel.Row) -> some View {
        let activeColor = row.colorHex.flatMap(NSColor.fromHex)
        let isPopoverOpen = Binding<Bool>(
            get: { openColorPopoverID == row.id },
            set: { open in openColorPopoverID = open ? row.id : nil }
        )

        return Button {
            openColorPopoverID = openColorPopoverID == row.id ? nil : row.id
        } label: {
            ZStack {
                if let activeColor {
                    Circle()
                        .fill(Color(nsColor: activeColor))
                        .frame(width: 18, height: 18)
                        .overlay(
                            Circle().stroke(Color.primary.opacity(0.20), lineWidth: 1)
                        )
                } else {
                    Circle()
                        .strokeBorder(
                            Color.secondary.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.2, dash: [2.5, 2]))
                        .frame(width: 18, height: 18)
                        .overlay(
                            Image(systemName: "paintpalette")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary)
                        )
                }
            }
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Choose workspace color")
        .popover(isPresented: isPopoverOpen, arrowEdge: .trailing) {
            colorPalettePopover(for: row)
        }
    }

    private func colorPalettePopover(for row: BulkRenameModel.Row) -> some View {
        let columns = Array(repeating: GridItem(.fixed(24), spacing: 8), count: 5)
        let selectedColorBinding = Binding<NSColor?>(
            get: { row.colorHex.flatMap(NSColor.fromHex) },
            set: { newColor in model.setColorHex(newColor?.toHexString(), for: row.id) }
        )

        return VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(BulkRenameModel.colorSwatches) { swatch in
                    let isSelected = row.colorHex?.uppercased() == swatch.hex.uppercased()
                    let swatchNSColor = NSColor.fromHex(swatch.hex) ?? .systemBlue
                    Button {
                        model.setColorHex(swatch.hex, for: row.id)
                        openColorPopoverID = nil
                    } label: {
                        ZStack {
                            Circle()
                                .fill(Color(nsColor: swatchNSColor))
                                .frame(width: 22, height: 22)
                                .overlay(
                                    Circle().stroke(
                                        isSelected ? Color.primary : Color.primary.opacity(0.18),
                                        lineWidth: isSelected ? 2 : 1)
                                )
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(Color(nsColor: swatchNSColor.contrastingTextColor))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .help(swatch.name)
                }
            }

            Divider()

            HStack(spacing: 8) {
                Text("Custom")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ColorWellView(
                    selectedColor: selectedColorBinding,
                    onColorChange: { newColor in
                        model.setColorHex(newColor?.toHexString(), for: row.id)
                    }
                )
                .frame(width: 34, height: 22)
                Spacer()
                if row.colorHex != nil {
                    Button("Clear") {
                        model.setColorHex(nil, for: row.id)
                        openColorPopoverID = nil
                    }
                    .font(.caption)
                }
            }
        }
        .padding(12)
        .frame(width: 186)
    }

    // MARK: - Quick List editor

    private var quickListEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Type or paste workspace names — one per line, or comma-separated.")
                .font(.caption)
                .foregroundColor(.secondary)

            HStack(alignment: .top, spacing: 12) {
                TextEditor(text: Binding(
                    get: { model.quickListText },
                    set: { model.applyQuickListText($0) }
                ))
                .font(.system(size: 13, design: .monospaced))
                .padding(6)
                .frame(minHeight: 168, maxHeight: 220)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 5) {
                    Text("Preview")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.secondary)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(model.quickListPreview().enumerated()), id: \.offset) { _, item in
                                HStack(spacing: 6) {
                                    Text(item.spaceLabel)
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundColor(.secondary)
                                        .frame(width: 20, alignment: .trailing)
                                    Text("→")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                    Text(item.name.isEmpty ? "Desktop \(item.spaceLabel)" : item.name)
                                        .font(.system(size: 12.5, weight: item.name.isEmpty ? .regular : .medium))
                                        .foregroundColor(item.name.isEmpty ? .secondary : .primary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(10)
                .frame(width: 175, alignment: .leading)
                .frame(minHeight: 168, maxHeight: 220)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            if model.hasChanges {
                Text(model.dirtyCount == 1
                     ? String(localized: "1 workspace edited")
                     : String(localized: "\(model.dirtyCount) workspaces edited"))
                    .font(.caption)
                    .foregroundColor(.accentColor)
            } else if isFloatingPanel {
                Text("↩ Next · ⌘↩ Save · Esc Close")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text("↩ Next · ⌘↩ Save changes")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            if model.hasChanges {
                Button("Revert") {
                    model.revertAll()
                }
            }

            if isFloatingPanel, let onCancel {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
            }

            Button(isFloatingPanel ? "Save" : "Apply") {
                commitAndNotify()
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!isFloatingPanel && !model.hasChanges)
        }
    }

    // MARK: - Helpers

    private func handleRowSubmit(for spaceID: String) {
        if let nextID = model.nextEditableSpaceID(after: spaceID) {
            focusedSpaceID = nextID
        } else {
            commitAndNotify()
        }
    }

    private func commitAndNotify() {
        model.commit()
        postSettingsChanged()
        onSave()
    }

    private func rowBackground(isFocused: Bool, isCurrent: Bool) -> Color {
        if isFocused {
            return Color.accentColor.opacity(0.08)
        }
        if isCurrent {
            return Color.primary.opacity(0.045)
        }
        return Color.primary.opacity(0.025)
    }

    private func rowBorder(isFocused: Bool, isCurrent: Bool) -> Color {
        if isFocused {
            return Color.accentColor.opacity(0.45)
        }
        if isCurrent {
            return Color.accentColor.opacity(0.22)
        }
        return Color.primary.opacity(0.07)
    }
}
