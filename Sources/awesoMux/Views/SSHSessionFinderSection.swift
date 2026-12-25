import AwesoMuxCore
import DesignSystem
import SwiftUI

@MainActor @Observable
final class SSHSessionFinderState {
    private(set) var inventory: SSHSessionInventory?
    private(set) var message: String?
    private(set) var isEnding = false
    var confirmation: SSHSessionInventory.Session?
    private var work: Task<Void, Never>?
    var isBusy: Bool { work != nil }

    func reset() {
        work?.cancel()
        work = nil
        inventory = nil
        message = nil
        isEnding = false
        confirmation = nil
    }

    func find(destination: String) {
        guard !isBusy else { return }
        inventory = nil
        message = nil
        work = Task {
            do {
                let result = try await SSHSessionFinder.live.list(destination: destination)
                guard !Task.isCancelled else { return }
                inventory = result
                finish()
            } catch {
                guard !Task.isCancelled else { return }
                finish((error as? SSHSessionLookupError ?? .lookupFailed).message)
            }
        }
    }

    func end(_ session: SSHSessionInventory.Session, destination: String) {
        guard !isBusy, let inventory, confirmation?.matches(session) == true else { return }
        confirmation = nil
        message = nil
        isEnding = true
        work = Task {
            do {
                let result = try await SSHSessionFinder.live.end(session, in: inventory, destination: destination)
                guard !Task.isCancelled else { return }
                switch result {
                case .changed(let fresh):
                    self.inventory = fresh
                    finish(String(localized: "This session changed, so it was not ended."))
                case .ended(let fresh):
                    self.inventory = fresh
                    finish(String(localized: "Ended “\(session.name.rawValue)”."))
                case .stillPresent(let fresh):
                    self.inventory = fresh
                    finish(String(localized: "The session is still there."))
                case .unconfirmed(let fresh):
                    self.inventory = fresh
                    finish(String(localized: "Couldn’t confirm whether the session ended."))
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.inventory = nil
                finish((error as? SSHSessionLookupError ?? .lookupFailed).message)
            }
        }
    }

    private func finish(_ message: String? = nil) {
        self.message = message
        work = nil
        isEnding = false
        var announcement = [message].compactMap { $0 }
        if let inventory {
            if !inventory.sessions.isEmpty {
                announcement.append(LocalizedPluralStrings.sessionManagerSessions(count: inventory.sessions.count))
            } else if inventory.skipped == 0 {
                announcement.append(String(localized: "No sessions found."))
            }
            if inventory.skipped > 0 {
                announcement.append(LocalizedPluralStrings.sshSessionsSkipped(count: inventory.skipped))
            }
        }
        TerminalAccessibilityAnnouncer.announce(announcement.joined(separator: " "), priority: .high)
    }
}

struct SSHSessionFinderSection: View {
    @Environment(\.awTextScale) private var textScale
    @Bindable var finder: SSHSessionFinderState
    let destination: String?
    let openSessions: [SSHExecution]
    let selectedName: RemoteSessionName?
    let choose: (RemoteSessionName) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(String(localized: "Find Sessions")) {
                    if let destination { finder.find(destination: destination) }
                }
                .awButtonStyle(.ghost)
                .disabled(destination == nil || finder.isBusy)
                if finder.isBusy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(progressMessage)
                    status(progressMessage)
                        .accessibilityHidden(true)
                }
            }
            if let message = finder.message {
                status(message)
            }
            if let inventory = finder.inventory {
                if !inventory.sessions.isEmpty {
                    List(inventory.sessions) { session in
                        row(session)
                    }
                    .dialogPickerList(rowCount: inventory.sessions.count, rowHeight: 72 * max(1, textScale), maxHeight: 220)
                    .accessibilityLabel(String(localized: "Remote sessions"))
                } else if inventory.skipped == 0 {
                    status(String(localized: "No sessions found."))
                }
                if inventory.skipped > 0 {
                    status(LocalizedPluralStrings.sshSessionsSkipped(count: inventory.skipped))
                }
            }
        }
        .sheet(item: $finder.confirmation) { session in
            if let destination {
                DecisionSheet(
                    title: String(localized: "End Session?"),
                    detail: endDetail(session, destination: destination),
                    action: String(localized: "End Session"),
                    cancel: { finder.confirmation = nil },
                    accept: { finder.end(session, destination: destination) }
                )
            }
        }
    }

    private var progressMessage: String {
        finder.isEnding ? String(localized: "Ending session…") : String(localized: "Looking for sessions…")
    }

    private func status(_ message: String) -> some View {
        Text(message)
            .awFont(AwFont.UI.label)
            .foregroundStyle(Color.aw.text2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func isOpen(_ session: SSHSessionInventory.Session) -> Bool {
        openSessions.contains { $0.target.sshDestination == destination && $0.sessionName == session.name }
    }

    private func row(_ session: SSHSessionInventory.Session) -> some View {
        let open = isOpen(session)
        let selected = selectedName == session.name && !open && !session.ended
        return HStack {
            if open || session.ended {
                rowDetail(session, open: open)
            } else {
                Button {
                    choose(session.name)
                } label: {
                    HStack {
                        rowDetail(session, open: open)
                        if selected {
                            Image(systemName: "checkmark").accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(finder.isBusy)
            }
            Button {
                finder.confirmation = session
            } label: {
                SessionEndIcon()
            }
            .buttonStyle(.plain)
            .disabled(finder.isBusy)
            .accessibilityLabel(String(localized: "End session “\(session.name.rawValue)”"))
            .help(String(localized: "End Session"))
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(session.name.rawValue)
    }

    private func rowDetail(_ session: SSHSessionInventory.Session, open: Bool) -> some View {
        let age = RelativeAge.string(sinceEpoch: session.created, now: Int(Date().timeIntervalSince1970))
        // amx can count one attached terminal as two clients, so show no number.
        let status =
            session.ended
            ? String(localized: "Shell ended")
            : open
                ? String(localized: "Open in awesoMux")
                : session.clients > 0 ? String(localized: "Connected") : String(localized: "Not connected")
        return VStack(alignment: .leading, spacing: 4) {
            Text(session.name.rawValue)
                .awFont(AwFont.UI.label)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(session.name.rawValue)
            Text(verbatim: "\(age) · \(status)")
            if let cwd = session.cwd {
                Text(cwd)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(cwd)
            }
        }
        .awFont(AwFont.UI.meta)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func endDetail(_ session: SSHSessionInventory.Session, destination: String) -> String {
        let detail =
            session.ended
            ? String(localized: "Remove “\(session.name.rawValue)” on “\(destination)”? Its shell has already ended.")
            : String(
                localized: "End “\(session.name.rawValue)” on “\(destination)”? The shell and everything running in it will stop."
            )
        if isOpen(session) {
            return detail + "\n\n" + String(localized: "This session is open in awesoMux.")
        }
        if session.clients > 0 {
            return detail + "\n\n" + String(localized: "This session may be in use in another window or on another device.")
        }
        return detail
    }
}
