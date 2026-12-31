import DesignSystem
import SwiftUI

struct ForgeReadStatusBanner: View {
    let title: String
    let detail: String
    let lastUpdated: Date?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .awFont(AwFont.Interface.label)
                .foregroundStyle(Color.awesoMux.status.needs)
                .accessibilityAddTraits(.isHeader)
            if let lastUpdated {
                let age = lastUpdated.formatted(.relative(presentation: .named))
                Text("Last updated \(age)")
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.railText)
            }
            Text(detail)
                .awFont(AwFont.Interface.body)
                .foregroundStyle(Color.awesoMux.railText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.awesoMux.surface.chrome, in: RoundedRectangle(cornerRadius: AwRadius.button))
        .padding(.top, 10)
    }

    static func retryDetail(_ problem: ForgeError) -> String? {
        guard case .paused(_, let until?) = problem else { return nil }
        let retry = until.formatted(.dateTime.hour().minute())
        return String(localized: "Next retry available at \(retry).")
    }
}

struct ForgeDiscussionHeading: View {
    let count: Int

    var body: some View {
        HStack {
            Text("Discussion").awFont(AwFont.Interface.label)
            Spacer(minLength: 0)
            if count > 0 {
                Text(count, format: .number)
                    .awFont(AwFont.Interface.meta)
                    .foregroundStyle(Color.awesoMux.railText)
                    .accessibilityHidden(true)
            }
        }
    }
}
