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
struct MiniAppBuildingCard: View {
    let name: String
    var status: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "Comma App") : name
        let detail = status?.trimmingCharacters(in: .whitespacesAndNewlines)
        let statusLine = (detail?.isEmpty == false) ? detail! : String(localized: "Building Comma app…")
        let borderWidth = max(0.5, 1 / displayScale)

        SurfaceGroup {
            ZStack {
                CommaTheme.bgSecondary
                phoneMockup(borderWidth: borderWidth)
                    .padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 224)
            .clipped()

            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(CommaTheme.borderPrimary, lineWidth: borderWidth)
                    )
                    .overlay(
                        Image("icon-square-grid")
                            .renderingMode(.template)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .foregroundStyle(CommaTheme.textTertiary)
                    )
                    .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(1)
                    Text(statusLine)
                        .font(.footnote)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, GroupedSurface.margin)
            .padding(.vertical, 12)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("mini-app-building-card")
    }

    private func phoneMockup(borderWidth: CGFloat) -> some View {
        let frameShape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            Capsule()
                .fill(CommaTheme.bgQuaternary)
                .frame(width: 48, height: 4)
                .frame(maxWidth: .infinity)
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(CommaTheme.bgQuaternary)
                .frame(width: 96, height: 10)
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(CommaTheme.bgTertiary)
                .frame(height: 56)
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .frame(height: 44)
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CommaTheme.bgTertiary)
                    .frame(height: 44)
            }
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(CommaTheme.bgQuaternary)
                .frame(width: 132, height: 8)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .frame(width: 210, height: 196)
        .background(CommaTheme.bgPrimary, in: frameShape)
        .overlay(
            Group {
                if !reduceMotion {
                    MiniAppBuildingSheen(isDark: colorScheme == .dark)
                }
            }
            .clipShape(frameShape)
            .allowsHitTesting(false)
        )
        .overlay(frameShape.strokeBorder(CommaTheme.borderPrimary, lineWidth: borderWidth))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.25 : 0.06), radius: 8, y: 2)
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
