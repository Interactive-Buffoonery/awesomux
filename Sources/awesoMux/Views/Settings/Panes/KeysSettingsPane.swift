import AppKit
import AwesoMuxConfig
import Carbon.HIToolbox
import DesignSystem
import SwiftUI

struct KeysSettingsPane: View {
    @Environment(AppSettingsStore.self) private var appSettingsStore
    @Environment(CustomCommandStore.self) private var customCommandStore
    @State private var editorRequest: CustomCommandEditorRequest?
    @State private var removalRequest: CustomCommand?
    @State private var collision: ShortcutCollisionMessage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsSection(index: 1, title: String(localized: "Cheatsheet", comment: "Keys settings title.")) {
                SettingsField(
                    label: String(localized: "Show cheatsheet", comment: "Keys settings label."),
                    hint: String(localized: "Open the searchable keyboard shortcuts overlay.", comment: "Keys settings hint."),
                    isFirst: true
                ) {
                    Button("Show Cheatsheet") {
                        NotificationCenter.default.post(
                            name: .awesoMuxKeyboardCheatsheetRequested,
                            object: nil
                        )
                    }
                    .buttonStyle(.bordered)
                }

                SettingsField(
                    label: String(localized: "Custom shortcuts", comment: "Keys settings label."),
                    hint: String(
                        localized: "Stored in config.toml and applied to menus and the command palette.", comment: "Keys settings hint.")
                ) {
                    Button("Reset All") {
                        appSettingsStore.keyboard.update { $0.shortcuts.removeAll() }
                        collision = nil
                    }
                    .buttonStyle(.bordered)
                    .disabled(appSettingsStore.keyboard.value.shortcuts.isEmpty)
                }
            }

            if let collision {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.awesoMux.peach)
                        .accessibilityHidden(true)
                    Text(collision.text)
                        .awFont(AwFont.Interface.label)
                        .foregroundStyle(Color.awesoMux.text)
                    Spacer(minLength: 0)
                }
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: AwRadius.button)
                        .fill(Color.awesoMux.surface.elevated)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: AwRadius.button)
                        .stroke(Color.awesoMux.border, lineWidth: 0.5)
                }
                .padding(.bottom, 8)
            }

            SettingsSection(index: 2, title: String(localized: "Ghostty keybinds", comment: "Keys settings title.")) {
                SettingsField(
                    label: String(localized: "App actions", comment: "Keys settings label."),
                    hint: String(
                        localized:
                            "Ghostty keybinds for app, window, workspace, split, config, and command-palette actions are ignored here. If the same chord is an awesoMux menu shortcut, awesoMux handles it first.",
                        comment: "Keys settings hint."),
                    isFirst: true
                ) {
                    Text("Use awesoMux shortcuts")
                        .foregroundStyle(Color.awesoMux.text2)
                }
            }

            ForEach(indexedSections, id: \.section.id) { indexed in
                KeysSection(
                    index: indexed.index,
                    section: indexed.section,
                    customIDs: Set(appSettingsStore.keyboard.value.shortcuts.keys),
                    onCapture: assignShortcut,
                    onReset: resetShortcut
                )
            }
            customCommandsSection
        }
        .sheet(item: $editorRequest) { request in
            CustomCommandEditorSheet(
                editing: request.command,
                onCancel: { editorRequest = nil },
                onSave: { name, command in
                    // Dismissal is gated on the store accepting the values, so
                    // a sheet-vs-store validation drift can't silently drop a
                    // save — a rejected save keeps the sheet open.
                    let saved: Bool
                    if let existing = request.command {
                        saved = customCommandStore.update(
                            id: existing.id,
                            name: name,
                            command: command
                        )
                    } else {
                        saved = customCommandStore.add(name: name, command: command) != nil
                    }
                    if saved {
                        editorRequest = nil
                    }
                }
            )
        }
        .sheet(item: $removalRequest) { command in
            DecisionSheet(
                title: String(localized: "Remove “\(command.name)”?"),
                detail: String(localized: "This can't be undone."),
                action: String(localized: "Remove"), cancel: { removalRequest = nil },
                accept: {
                    customCommandStore.remove(id: command.id)
                    removalRequest = nil
                }
            )
        }
    }

    private var customCommandsSection: some View {
        SettingsSection(
            index: indexedSections.count + 3,
            title: String(
                localized: "Custom Commands",
                comment: "Keys settings section title for user-defined command shortcuts"
            ),
            subtitle: String(
                localized: "Saved shell commands that appear in the command palette and run in a new workspace tab.",
                comment: "Keys settings section subtitle explaining custom command shortcuts"
            )
        ) {
            ForEach(
                Array(customCommandStore.commands.enumerated()),
                id: \.element.id
            ) { index, command in
                SettingsField(
                    label: command.name,
                    hint: command.command,
                    // Give the saved command more contrast than settings guidance.
                    hintColor: Color.awesoMux.text,
                    hintLineLimit: 2,
                    isFirst: index == 0
                ) {
                    HStack(spacing: 8) {
                        Button(
                            String(
                                localized: "Edit…",
                                comment: "Button that opens the editor for an existing custom command"
                            )
                        ) {
                            editorRequest = CustomCommandEditorRequest(command: command)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(
                            String(
                                localized: "Edit \(command.name)",
                                comment: "Accessibility label for the edit button of a named custom command"
                            ))

                        Button(
                            String(
                                localized: "Remove",
                                comment: "Button that deletes a custom command"
                            ), role: .destructive
                        ) {
                            removalRequest = command
                        }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(
                            String(
                                localized: "Remove \(command.name)",
                                comment: "Accessibility label for the remove button of a named custom command"
                            ))
                    }
                }
            }

            SettingsField(
                label: String(
                    localized: "New command",
                    comment: "Settings field label for the add-custom-command button"
                ),
                hint: String(
                    localized: "Give it a name and a single-line shell command.",
                    comment: "Settings field hint for the add-custom-command button"
                ),
                isFirst: customCommandStore.commands.isEmpty
            ) {
                Button(
                    String(
                        localized: "Add Command…",
                        comment: "Button that opens the editor to create a custom command"
                    )
                ) {
                    editorRequest = CustomCommandEditorRequest(command: nil)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private struct IndexedSection {
        let index: Int
        let section: KeyboardShortcutSection
    }

    private var indexedSections: [IndexedSection] {
        KeyboardShortcutCatalog.settingsSections(keyboard: appSettingsStore.keyboard.value)
            .enumerated()
            .map { offset, section in
                IndexedSection(index: offset + 3, section: section)
            }
    }

    private func assignShortcut(_ candidate: ShortcutBindingConfig, to bindingID: String) {
        if let message = KeyboardShortcutCatalog.validationMessage(for: candidate) {
            collision = ShortcutCollisionMessage(text: message)
            return
        }

        // Check against the store's current value BEFORE mutating anything;
        // assigning first would make the write dead work on the collision path.
        if let duplicate = KeyboardShortcutCatalog.collision(
            for: candidate,
            assigning: bindingID,
            keyboard: appSettingsStore.keyboard.value
        ) {
            collision = ShortcutCollisionMessage(
                text: "That shortcut is already used by \(duplicate.action)."
            )
            return
        }

        var keyboard = appSettingsStore.keyboard.value
        keyboard.shortcuts[bindingID] = candidate
        appSettingsStore.keyboard.update { $0 = keyboard }
        collision = nil
    }

    private func resetShortcut(_ bindingID: String) {
        appSettingsStore.keyboard.update { $0.shortcuts.removeValue(forKey: bindingID) }
        collision = nil
    }
}

private struct KeysSection: View {
    let index: Int
    let section: KeyboardShortcutSection
    let customIDs: Set<String>
    let onCapture: (ShortcutBindingConfig, String) -> Void
    let onReset: (String) -> Void

    var body: some View {
        SettingsSection(index: index, title: section.title) {
            ForEach(Array(section.entries.enumerated()), id: \.element.id) { rowIndex, entry in
                KeysRow(
                    entry: entry,
                    isFirst: rowIndex == 0,
                    customIDs: customIDs,
                    onCapture: onCapture,
                    onReset: onReset
                )
            }
        }
    }
}

private struct KeysRow: View {
    let entry: KeyboardShortcutEntry
    let isFirst: Bool
    let customIDs: Set<String>
    let onCapture: (ShortcutBindingConfig, String) -> Void
    let onReset: (String) -> Void

    var body: some View {
        SettingsField(label: entry.action, isFirst: isFirst) {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(entry.bindings.enumerated()), id: \.element.id) { index, binding in
                    HStack(spacing: 8) {
                        if index > 0 {
                            Text("or")
                                .awFont(AwFont.Mono.kbd)
                                .foregroundStyle(Color.awesoMux.textFaint)
                                .accessibilityHidden(true)
                        }
                        ShortcutChordView(binding: binding)
                        ShortcutCaptureButton(binding: binding) { captured in
                            onCapture(captured, binding.id)
                        }
                        Button("Reset") {
                            onReset(binding.id)
                        }
                        .buttonStyle(.bordered)
                        .disabled(!customIDs.contains(binding.id))
                    }
                }
            }
        }
    }
}
