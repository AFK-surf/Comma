import CommaCore
import SwiftUI
import XCTest
@testable import Comma

/// The share sheet's panel as the extension shows it, over a page: a web page shared from Safari (light and dark), the
/// microphone recording, photos, no session, and the message sent (light and dark). `SHARE_SHOTS` names a directory to
/// write the PNGs to.
@MainActor final class ShareScreenshotTests: XCTestCase {
    private static let workspace = Workspace(id: "w1", groupID: "g1", name: "Home")
    private static let snapshot = ShareExtensionSnapshot(backendOrigin: "https://salix.comma.surf", accountUserID: "u1",
                                                         workspace: workspace, routerConversationID: "router")

    private static var product: SharePayload {
        SharePayload(url: URL(string: "https://www.trailshop.example/p/aero-runner-2")!,
                     title: "Aero Runner 2 – Lightweight trail running shoe",
                     summary: "Breathable mesh, 8 mm drop, Vibram outsole.",
                     thumbnail: art(symbol: "shoe.fill", colors: [UIColor(red: 1, green: 0.55, blue: 0.3, alpha: 1), UIColor(red: 0.95, green: 0.3, blue: 0.4, alpha: 1)]))
    }

    func testWebPageLight() async throws {
        let model = ShareComposerModel(account: .ready, payload: Self.product, snapshot: Self.snapshot)
        model.text = "Is this a good deal? Compare it with last year's model."
        try await capture("share-01-webpage-light", model: model, style: .light)
    }

    func testWebPageDark() async throws {
        let model = ShareComposerModel(account: .ready, payload: Self.product, snapshot: Self.snapshot)
        model.text = "Is this a good deal? Compare it with last year's model."
        try await capture("share-01-webpage-dark", model: model, style: .dark)
    }

    func testDictatingDark() async throws {
        let model = ShareComposerModel(account: .ready, payload: Self.product, snapshot: Self.snapshot)
        let start = CACurrentMediaTime()
        // A voice: syllables rising and falling.
        model.stagedDictation = (.recording, {
            let t = CACurrentMediaTime() - start
            return CGFloat(max(0, 0.55 + 0.4 * sin(t * 9) * sin(t * 2.3)))
        })
        try await capture("share-02-dictating-dark", model: model, style: .dark, settle: .milliseconds(2600))
    }

    func testImagesLight() async throws {
        let directory = SharePayloadLoader.directoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let photos = try [art(symbol: "mountain.2.fill", colors: [.systemTeal, .systemBlue], side: 1200),
                          art(symbol: "tram.fill", colors: [.systemPink, .systemOrange], side: 1200)].enumerated().map { index, data in
            let url = directory.appendingPathComponent("IMG_010\(index).png")
            try data.write(to: url)
            return ShareAttachment(filename: url.lastPathComponent, contentType: "image/png", fileURL: url, byteSize: data.count)
        }
        var payload = SharePayload(attachments: photos)
        payload.thumbnail = SharePayloadLoader.thumbnail(at: photos[0].fileURL)
        let model = ShareComposerModel(account: .ready, payload: payload, snapshot: Self.snapshot)
        model.text = "Add these to the itinerary: day 2, Arashiyama."
        try await capture("share-03-image-light", model: model, style: .light)
    }

    func testSignedOutLight() async throws {
        let model = ShareComposerModel(account: .signedOut, payload: Self.product, snapshot: nil)
        try await capture("share-04-signed-out-light", model: model, style: .light)
    }

    func testSentLight() async throws {
        let model = ShareComposerModel(account: .ready, payload: Self.product, snapshot: Self.snapshot, sending: .sent)
        model.text = "Is this a good deal? Compare it with last year's model."
        try await capture("share-05-sent-light", model: model, style: .light)
    }

    func testSentDark() async throws {
        let model = ShareComposerModel(account: .ready, payload: Self.product, snapshot: Self.snapshot, sending: .sent)
        model.text = "Is this a good deal? Compare it with last year's model."
        try await capture("share-06-sent-dark", model: model, style: .dark)
    }

    // MARK: Capture

    private func capture(_ name: String, model: ShareComposerModel, style: UIUserInterfaceStyle,
                         settle: Duration = .milliseconds(900)) async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.overrideUserInterfaceStyle = style
        // As the system shows it on iOS 27: the page dimmed under a full-height sheet, the keyboard down.
        let root = UIHostingController(rootView: ZStack(alignment: .bottom) {
            HostPage().overlay(Color.black.opacity(0.35)).ignoresSafeArea()
            // The sheet runs on under the home indicator: its surface reaches the bottom edge, its content stops at
            // the safe area.
            ShareSheetView(model: model, autoFocus: false)
                .mask { UnevenRoundedRectangle(topLeadingRadius: 34, topTrailingRadius: 34, style: .continuous).ignoresSafeArea(edges: .bottom) }
                .padding(.top, 10)
        })
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKeyAndVisible() }
        try await Task.sleep(for: settle)
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: image); attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        guard let path = ProcessInfo.processInfo.environment["SHARE_SHOTS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(name + ".png"))
    }
}

/// A page under the panel, as a browser shows a product.
private struct HostPage: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            RoundedRectangle(cornerRadius: 12).fill(Color(uiColor: .secondarySystemBackground)).frame(height: 36)
            RoundedRectangle(cornerRadius: 18)
                .fill(LinearGradient(colors: [Color(red: 1, green: 0.55, blue: 0.3), Color(red: 0.95, green: 0.3, blue: 0.4)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(height: 260)
                .overlay(Image(systemName: "shoe.fill").font(.system(size: 96)).foregroundStyle(.white))
            Text(verbatim: "Aero Runner 2").font(.title.bold())
            Text(verbatim: "$129.00").font(.title3)
            ForEach(0..<4, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 6).fill(Color(uiColor: .tertiarySystemFill)).frame(height: 14)
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

/// A square picture of `symbol` on a gradient, as PNG.
@MainActor private func art(symbol: String, colors: [UIColor], side: CGFloat = 256) -> Data {
    let size = CGSize(width: side, height: side)
    let image = UIGraphicsImageRenderer(size: size).image { context in
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors.map(\.cgColor) as CFArray, locations: [0, 1])!
        context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: side, y: side), options: [])
        let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: side * 0.4, weight: .semibold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
        if let glyph {
            glyph.draw(at: CGPoint(x: (side - glyph.size.width) / 2, y: (side - glyph.size.height) / 2))
        }
    }
    return image.pngData()!
}
