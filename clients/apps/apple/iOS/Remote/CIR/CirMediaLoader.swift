import SwiftUI
import UIKit
import CommaCore

/// Authenticated CAS UI media cache & loader for CIR `Media` and `Faces`.
/// - `/v1/comma/cas/ui/...` paths are ALWAYS fetched through Core's authenticated `files.read`
///   (`{ source: "ui-cas-media", path }`), never via unauthenticated direct HTTP.
/// - Singleflight deduplication prevents duplicate Core reads for concurrent mounts of the same path.
/// - Images are downsampled off the main actor via `ChatImageDecode.image(data:maxPixel:)` before caching.
/// - Safe public `https://` URLs load through `AsyncImage` after strict `CirSecurity.isSafeHttpsUrl` validation.
@MainActor final class CirMediaCache {
    static let shared = CirMediaCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 24 << 20 // 24 MiB bounded decoded image cache
        c.countLimit = 96
        return c
    }()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    private var accountID: String?

    init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.cache.removeAllObjects() }
        }
    }

    func resetIfAccountChanged(_ userID: String?) {
        if accountID != userID {
            accountID = userID
            cache.removeAllObjects()
            for task in inFlight.values { task.cancel() }
            inFlight.removeAll()
        }
    }

    func loadCasImage(path: String, store: CommaStore?, maxPixel: Int = 1080) async -> UIImage? {
        guard CirSecurity.isSignedCasUiMediaPath(path), let store else { return nil }
        let userID = store.session?.user.id
        resetIfAccountChanged(userID)
        let bucket = max(120, min(2048, maxPixel))
        let key = "\(userID ?? "")|\(bucket)|\(path)"
        if let cached = cache.object(forKey: key as NSString) {
            return cached
        }
        let task: Task<UIImage?, Never>
        if let existing = inFlight[key] {
            task = existing
        } else {
            let core = store.core
            let created = Task<UIImage?, Never> {
                guard !Task.isCancelled,
                      let answer = try? await core.object("files.read", ["source": "ui-cas-media", "path": path]),
                      !Task.isCancelled,
                      let data = CoreBytes.read(answer["bytes"]),
                      let decoded = try? await ChatImageDecode.image(data: data, maxPixel: bucket) else {
                    return nil
                }
                return decoded
            }
            inFlight[key] = created
            task = created
        }
        let decoded = await task.value
        if inFlight[key] == task {
            inFlight[key] = nil
        }
        guard !Task.isCancelled, accountID == userID, let decoded else { return nil }
        let cost = Int(decoded.size.width * decoded.scale * decoded.size.height * decoded.scale) * 4
        cache.setObject(decoded, forKey: key as NSString, cost: max(cost, 1))
        return decoded
    }
}

/// Renders a CIR `Media` node image via authenticated CAS UI channel or validated public HTTPS.
struct CirMediaImageView: View {
    let src: String?
    let alt: String?
    let caption: String?
    let width: CGFloat?
    let height: CGFloat?
    let aspectRatio: CGFloat?
    let isTile: Bool
    let store: CommaStore?

    @State private var casImage: UIImage?
    @State private var loadedCas = false
    @Environment(\.displayScale) private var displayScale

    private var cornerRadius: CGFloat { isTile ? 10 : 12 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            mediaContent
                .frame(maxWidth: width ?? .infinity)
                .frame(height: height)
                .modifier(OptionalAspectRatioModifier(ratio: height == nil ? aspectRatio : nil))
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(CommaTheme.borderSecondary, lineWidth: 1 / displayScale)
                )
                .accessibilityLabel(alt ?? caption ?? String(localized: "Image"))

            if let caption, !caption.isEmpty, !isTile {
                Text(verbatim: caption)
                    .font(.caption)
                    .foregroundStyle(CommaTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: src) {
            let targetSrc = src
            casImage = nil
            loadedCas = false
            guard let targetSrc, CirSecurity.isSignedCasUiMediaPath(targetSrc) else { return }
            let targetPx = isTile ? 540 : 1080
            let loaded = await CirMediaCache.shared.loadCasImage(path: targetSrc, store: store, maxPixel: targetPx)
            guard !Task.isCancelled, src == targetSrc else { return }
            casImage = loaded
            loadedCas = true
        }
    }

    @ViewBuilder private var mediaContent: some View {
        if let src, CirSecurity.isSignedCasUiMediaPath(src) {
            if let casImage {
                Image(uiImage: casImage)
                    .resizable()
                    .scaledToFill()
                    .frame(maxHeight: isTile ? 140 : 260)
                    .clipped()
            } else if loadedCas {
                placeholder
            } else {
                CommaTheme.imagePlaceholder
                    .frame(height: height ?? (isTile ? 96 : 160))
                    .overlay { ProgressView().controlSize(.small) }
            }
        } else if let src, CirSecurity.isSafeHttpsUrl(src), let url = URL(string: src) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let img):
                    img.resizable()
                        .scaledToFill()
                        .frame(maxHeight: isTile ? 140 : 260)
                        .clipped()
                case .failure:
                    placeholder
                case .empty:
                    CommaTheme.imagePlaceholder
                        .frame(height: height ?? (isTile ? 96 : 160))
                        .overlay { ProgressView().controlSize(.small) }
                @unknown default:
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            CommaTheme.imagePlaceholder
            VStack(spacing: 4) {
                CentralIcon("central-images-1", size: 18)
                    .foregroundStyle(CommaTheme.textTertiary)
                if let alt, !alt.isEmpty {
                    Text(verbatim: alt)
                        .font(.caption)
                        .foregroundStyle(CommaTheme.textTertiary)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                }
            }
        }
        .frame(height: height ?? (isTile ? 88 : 140))
    }
}

private struct OptionalAspectRatioModifier: ViewModifier {
    let ratio: CGFloat?
    func body(content: Content) -> some View {
        if let ratio, ratio > 0.1, ratio < 10 {
            content.aspectRatio(ratio, contentMode: .fit)
        } else {
            content
        }
    }
}

/// Overlapping people avatar stack (`Faces`) for CIR `Surface` / `Item` headers.
/// Supports authenticated CAS UI `src`, validated HTTPS `src`, and deterministic initials fallback.
struct CirPersonItem: Equatable, Sendable {
    let name: String
    let src: String?
}

struct CirFacesView: View {
    let people: [CirPersonItem]
    let store: CommaStore?
    var size: CGFloat = 20
    var maxVisible: Int = 4

    var body: some View {
        let shown = Array(people.prefix(maxVisible))
        let overflow = max(0, people.count - shown.count)
        HStack(spacing: -5) {
            ForEach(Array(shown.enumerated()), id: \.offset) { _, person in
                CirFaceAvatar(person: person, store: store, size: size)
                    .overlay(Circle().strokeBorder(CommaTheme.cardPrimary, lineWidth: 1.5))
            }
            if overflow > 0 {
                Text(verbatim: "+\(overflow)")
                    .font(.system(size: max(9, size * 0.45), weight: .semibold).monospacedDigit())
                    .foregroundStyle(CommaTheme.textSecondary)
                    .frame(width: size, height: size)
                    .background(CommaTheme.bgTertiary, in: Circle())
                    .overlay(Circle().strokeBorder(CommaTheme.cardPrimary, lineWidth: 1.5))
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(people.map(\.name).joined(separator: ", "))
    }
}

private struct CirFaceAvatar: View {
    let person: CirPersonItem
    let store: CommaStore?
    let size: CGFloat
    @State private var casImage: UIImage?

    var body: some View {
        Group {
            if let casImage {
                Image(uiImage: casImage).resizable().scaledToFill()
            } else if let src = person.src, CirSecurity.isSafeHttpsUrl(src), let url = URL(string: src) {
                AsyncImage(url: url) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        initialsCircle
                    }
                }
            } else {
                initialsCircle
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: person.src) {
            let targetSrc = person.src
            casImage = nil
            guard let targetSrc, CirSecurity.isSignedCasUiMediaPath(targetSrc) else { return }
            let loaded = await CirMediaCache.shared.loadCasImage(path: targetSrc, store: store, maxPixel: 160)
            guard !Task.isCancelled, person.src == targetSrc else { return }
            casImage = loaded
        }
    }

    private var initialsCircle: some View {
        ZStack {
            tint.opacity(0.16)
            Text(verbatim: initials)
                .font(.system(size: max(9, size * 0.46), weight: .semibold))
                .foregroundStyle(tint)
        }
    }

    private var initials: String {
        let words = person.name.split(separator: " ").prefix(2)
        let letters = String(words.compactMap(\.first)).uppercased()
        return letters.isEmpty ? "?" : letters
    }

    private var tint: Color {
        let palette: [Color] = [
            CommaTheme.brandSolid, CommaTheme.agentAvatar, CommaTheme.successPrimary,
            CommaTheme.textWarning, CommaTheme.threadUnread, CommaTheme.textSecondary,
        ]
        let sum = person.name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }
}
