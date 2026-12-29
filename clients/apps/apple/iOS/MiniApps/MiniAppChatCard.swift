import SwiftUI

struct MiniAppCardValue: Identifiable, Equatable, Sendable {
    let appID: String
    let version: Int
    let name: String
    let summary: String
    let conversationID: String
    var id: String { appID + ":" + String(version) + ":" + conversationID }

    init(appID: String, version: Int, name: String, summary: String, conversationID: String) {
        self.appID = appID
        self.version = version
        self.name = name
        self.summary = summary
        self.conversationID = conversationID
    }

    init?(_ json: NSDictionary) {
        guard let app = json.string("appId"), !app.isEmpty, let version = json.int("appVersion"), version > 0,
              let conversation = json.string("conversationId") else { return nil }
        appID = app; self.version = version; conversationID = conversation
        name = json.string("name") ?? String(localized: "App"); summary = json.string("summary") ?? ""
    }
}

/// A launch card, not a background WebView. Only an explicit press starts the restricted preview.
struct MiniAppChatCard: View {
    let app: MiniAppCardValue
    let open: () -> Void
    @Environment(\.inlineTaskStore) private var store

    var body: some View {
        Button(action: open) {
            SurfaceGroup {
                if let store, let workspace = store.workspace {
                    MiniAppArtwork(store: store, url: "/v1/comma/apps/\(app.appID)/screenshots/0?v=\(app.version)", via: ["workspace": workspace.id])
                        .frame(maxWidth: .infinity)
                    HStack {
                        MiniAppArtwork(store: store, url: "/v1/comma/apps/\(app.appID)/icon?v=\(app.version)", via: ["workspace": workspace.id], icon: true)
                        SettingsRow(Text(app.name), value: Text("v\(app.version)")) { SettingsChevron() }
                    }.padding(.leading, GroupedSurface.margin)
                } else {
                    SettingsRow(Text(app.name), icon: "icon-square-grid", value: Text("v\(app.version)")) { SettingsChevron() }
                }
                if !app.summary.isEmpty { SettingsRow(Text(app.summary)).lineLimit(3) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the preview of version \(app.version)")
        .accessibilityIdentifier("mini-app-preview-" + app.appID)
    }
}

/// Dedicated building placeholder shown under a Router Chat Task card while a Comma App's first version is building.
/// Matches Desktop's `MiniAppBuildingCard` geometry: 240pt stage with a flush-bottom 234pt phone silhouette and a 64pt footer.
struct MiniAppBuildingCard: View {
    let name: String
    var status: String? = nil
    var open: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "Comma App") : name
        let detail = status?.trimmingCharacters(in: .whitespacesAndNewlines)
        let statusLine = (detail?.isEmpty == false) ? detail! : String(localized: "Building Comma app…")
        let borderWidth = max(0.5, 1 / displayScale)
        let cardShape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        let card = VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                CommaTheme.bgTertiary
                phoneMockup(borderWidth: borderWidth)
                    .padding(.top, 16)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 240)
            .clipped()

            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .overlay(
                        Image("icon-square-grid")
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .foregroundStyle(CommaTheme.textQuaternary)
                    )
                    .frame(width: 40, height: 40)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(1)
                    Text(statusLine)
                        .font(.caption)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .frame(height: 64)
            .background(CommaTheme.bgPrimary)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(CommaTheme.borderPrimary)
                    .frame(height: borderWidth)
            }
        }
        .background(CommaTheme.bgPrimary)
        .clipShape(cardShape)
        .overlay(cardShape.strokeBorder(CommaTheme.borderPrimary, lineWidth: borderWidth))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.20 : 0.04), radius: 4, y: 1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mini-app-building-card")

        if let open {
            Button(action: open) { card }
                .buttonStyle(.plain)
        } else {
            card
        }
    }

    private func phoneMockup(borderWidth: CGFloat) -> some View {
        let phoneShape = UnevenRoundedRectangle(
            topLeadingRadius: 16,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: 16,
            style: .continuous
        )
        return VStack(spacing: 8) {
            HStack {
                Capsule()
                    .fill(CommaTheme.bgTertiary)
                    .frame(width: 48, height: 8)
                Spacer(minLength: 0)
                Circle()
                    .fill(CommaTheme.bgTertiary)
                    .frame(width: 16, height: 16)
            }

            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .overlay(
                        Image("icon-square-grid")
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 20, height: 20)
                            .foregroundStyle(CommaTheme.textQuaternary)
                    )
                    .frame(width: 40, height: 40)

                Capsule()
                    .fill(CommaTheme.bgTertiary)
                    .frame(width: 96, height: 10)

                Capsule()
                    .fill(CommaTheme.bgSecondary)
                    .frame(width: 64, height: 8)
            }
            .padding(.top, 16)
            .padding(.bottom, 8)

            VStack(spacing: 6) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(CommaTheme.bgSecondary)
                    .frame(height: 40)

                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(CommaTheme.bgSecondary)
                        .frame(height: 32)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(CommaTheme.bgSecondary)
                        .frame(height: 32)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .frame(width: 234)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(CommaTheme.bgPrimary, in: phoneShape)
        .overlay(
            Group {
                if !reduceMotion {
                    MiniAppBuildingSheen(isDark: colorScheme == .dark)
                }
            }
            .clipShape(phoneShape)
            .allowsHitTesting(false)
        )
        .overlay(phoneShape.strokeBorder(CommaTheme.borderPrimary, lineWidth: borderWidth))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.05), radius: 6, y: 1)
    }
}

/// GPU-composited pure-white shimmer sweep inside the phone silhouette (silent during rest window & Reduce Motion).
private struct MiniAppBuildingSheen: View {
    let isDark: Bool
    @State private var sweep = false

    var body: some View {
        GeometryReader { proxy in
            let bandWidth = proxy.size.width * 0.55
            LinearGradient(
                colors: [
                    Color.white.opacity(0),
                    Color.white.opacity(isDark ? 0.08 : 0.60),
                    Color.white.opacity(0),
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: bandWidth)
            .rotationEffect(.degrees(14))
            .offset(x: sweep ? proxy.size.width * 1.45 : -bandWidth * 1.45)
            .onAppear {
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: false)) {
                    sweep = true
                }
            }
        }
    }
}
