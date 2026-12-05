//
//  Shortcuts.swift
//  Spaceman
//
//  Created by René Uittenbogaard on 2026-05-13.
//  Co-author: Claude Code
//

import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    static let refresh = Self(
        "refresh",
        default: .init(.r, modifiers: [.control, .option, .command]))
    static let preferences = Self(
        "preferences",
        default: .init(.p, modifiers: [.control, .option, .command]))
    static let workspacePicker = Self(
        "workspacePicker",
        default: .init(.k, modifiers: [.control, .option, .command]))
    static let moveWindowPicker = Self(
        "moveWindowPicker",
        default: .init(.m, modifiers: [.control, .option, .command]))
    static let quickRename = Self(
        "quickRename",
        default: .init(.n, modifiers: [.control, .option, .command]))
    static let remoteTmux = Self(
        "remoteTmux",
        default: .init(.t, modifiers: [.control, .option, .command]))
    static let tileMonitor = Self(
        "tileMonitor",
        default: .init(.l, modifiers: [.control, .option, .command]))
    static let zoomWindow = Self(
        "zoomWindow",
        default: .init(.z, modifiers: [.control, .option, .command]))
    static let switchUp = Self(
        "switchUp",
        default: .init(.upArrow, modifiers: [.control, .command]))
    static let switchDown = Self(
        "switchDown",
        default: .init(.downArrow, modifiers: [.control, .command]))
    static let switchBack = Self(
        "switchBack",
        default: .init(.delete, modifiers: [.control, .command]))
}
