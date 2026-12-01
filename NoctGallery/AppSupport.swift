import SwiftUI

struct AppSupportCard: View {
    @Environment(\.openURL) private var openURL
    @State private var reviewMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Support & feedback", systemImage: "questionmark.circle")
                .font(.headline)

            Button(action: openReview) {
                Label("Leave a Review", systemImage: "star.bubble")
            }
            .accessibilityIdentifier("app.support.review")

            if let reviewMessage {
                Text(reviewMessage).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { informationLinks }
                VStack(alignment: .leading, spacing: 12) { informationLinks }
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .buttonStyle(.borderless)
    }

    @ViewBuilder private var informationLinks: some View {
        if let url = informationURL(forKey: "AppSupportURL") {
            Link("Contact Support", destination: url)
                .accessibilityIdentifier("app.support.contact")
        }
        if let url = informationURL(forKey: "AppSupportPrivacyPolicyURL") {
            Link("Privacy Policy", destination: url)
                .accessibilityIdentifier("app.support.privacy")
        }
    }

    private func informationURL(forKey key: String) -> URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String,
              let url = URL(string: value), url.scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private func openReview() {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "AppSupportAppleID") as? String,
              let appID = UInt64(value), appID > 0,
              let url = URL(string: "https://apps.apple.com/app/id\(appID)?action=write-review") else {
            reviewMessage = "Reviews are available after release. For beta feedback, use TestFlight."
            return
        }

        reviewMessage = nil
        openURL(url) { accepted in
            if !accepted { reviewMessage = "The App Store could not be opened. Please try again." }
        }
    }
}
