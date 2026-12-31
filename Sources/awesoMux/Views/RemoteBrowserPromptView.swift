import Foundation
import DesignSystem
import Observation
import SwiftUI

@MainActor
@Observable
final class RemoteBrowserPromptChoice {
    var remember = false
}

struct RemoteBrowserPromptView: View {
    let source: String
    let url: URL
    let warning: String?
    @Bindable var choice: RemoteBrowserPromptChoice
    let canRemember: Bool
    var rememberUnavailableReason: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(url.host ?? "")
                    .awFont(AwFont.Interface.title)
                    .textSelection(.enabled)
                Text(url.absoluteString)
                    .awFont(AwFont.Mono.body)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let warning {
                    Text(warning)
                        .awFont(AwFont.Interface.body)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let rememberUnavailableReason {
                    Text(rememberUnavailableReason)
                        .awFont(AwFont.Interface.meta)
                        .foregroundStyle(.secondary)
                }
                if canRemember {
                    Toggle(
                        String(
                            localized: "Always allow \(source) to open links to \(url.host ?? "")",
                            comment: "Remember a browser permission; first argument is the SSH destination, second is the website hostname"
                        ),
                        isOn: $choice.remember
                    )
                    .awFont(AwFont.Interface.body)
                    Text(
                        String(
                            localized:
                                "Only this website, HTTP or HTTPS, and port are allowed. Change it in Settings → Workspaces → Managed SSH.",
                            comment:
                                "Explanation that a saved browser permission covers only the exact website origin and where to revoke it"
                        )
                    )
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        }
        .frame(width: 420)
    }
}
