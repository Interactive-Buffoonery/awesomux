import DesignSystem
import SwiftUI

struct LayoutPresetSheet: View {
    let destination: URL
    let save: (String, Bool) throws -> URL
    let message: (Error) -> String
    let finish: (URL?) -> Void
    @State private var draft = ""
    @State private var collision: String?
    @State private var error: String?
    @FocusState private var focused: Bool

    private var name: String? { LayoutPresetStore.sanitizedPresetName(draft) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let collision {
                Text("Replace Existing Preset?").dialogTitle()
                Text("Replacing “\(collision)” overwrites its saved layout.")
                    .fixedSize(horizontal: false, vertical: true)
                path(for: collision)
                AwDecisionFooter(
                    action: String(localized: "Replace"),
                    hint: String(localized: "Press ⌘Return to replace. Return or Esc cancels."),
                    cancel: { self.collision = nil }, accept: { submit(collision, replace: true) })
            } else {
                Text("Save Layout as Preset").dialogTitle()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Preset name").awFont(AwFont.Interface.label)
                    TextField("Preset name", text: $draft)
                        .dialogField().labelsHidden().accessibilityLabel("Preset name").focused($focused)
                        .onChange(of: draft) { error = nil }
                        .task { focused = true }
                    if name == nil && !draft.isEmpty {
                        feedback(String(localized: "Use A–Z, a–z, 0–9, spaces, hyphens or underscores, up to 64 characters."))
                    }
                }
                path(for: name)
                if let error { feedback(error) }
                HStack {
                    Spacer()
                    Button("Cancel") { finish(nil) }.keyboardShortcut(.cancelAction).awButtonStyle(.ghost)
                    Button("Save") {
                        if let name { submit(name, replace: false) }
                    }
                    .keyboardShortcut(.defaultAction).awButtonStyle(.primary).disabled(name == nil)
                }
            }
        }
        .dialogCard(width: 480)
    }

    private func path(for name: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Destination").awFont(AwFont.Interface.label)
            Text(verbatim: name.map { destination.appendingPathComponent($0 + ".json").path } ?? destination.path)
                .awFont(AwFont.Mono.meta).foregroundStyle(Color.awesoMux.railText)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func feedback(_ text: String) -> some View {
        Text(text).awFont(AwFont.Interface.label).foregroundStyle(Color.awesoMux.red)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { AccessibilityNotification.Announcement(text).post() }
    }

    private func submit(_ name: String, replace: Bool) {
        do {
            finish(try save(name, replace))
        } catch let failure as NSError where !replace && failure.domain == NSPOSIXErrorDomain && failure.code == EEXIST {
            collision = name
            AccessibilityNotification.Announcement(String(localized: "Replace existing preset?")).post()
        } catch {
            collision = nil
            self.error = message(error)
            focused = true
        }
    }
}
