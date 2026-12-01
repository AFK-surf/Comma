import SwiftUI
import UIKit

/// One share card to hand out: the picture of a selection, made once when the member asks for it and written as a PNG
/// file, which the share sheet names it by.
struct ShareImageRequest: Identifiable {
    let id = UUID()
    let card: ShareCardImage
    let file: URL

    @MainActor init?(_ share: SelectionShare, title: String, date: Date = .now) {
        let card = ShareCardRenderer.render(ShareCardText.plan(share), title: title, date: date)
        let name = "comma-share-\(ShareCardRenderer.dateLabel(date).replacingOccurrences(of: ".", with: "")).png"
        // In the temporary directory under its own name, replacing an earlier one of the same day.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("share-image", isDirectory: true)
        let file = directory.appendingPathComponent(name)
        guard let png = card.image.pngData(),
              (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              (try? png.write(to: file, options: .atomic)) != nil else { return nil }
        self.card = card
        self.file = file
    }
}

/// The system share sheet with a selection's share card. Its Copy puts the picture on the pasteboard and its Save
/// Image adds it to Photos; the system asks for add-only Photos access there (`NSPhotoLibraryAddUsageDescription`),
/// and the app itself asks for none.
struct ShareImageSheet: UIViewControllerRepresentable {
    let request: ShareImageRequest

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [request.file], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
