import ImageIO
import SwiftUI

extension GalleryReviewedExport {
    @concurrent
    func photoForReview(maximumEdge: Int) async -> CGImage? {
        let edge = min(maximumEdge, max(inspection.width, inspection.height))
        guard kind == .photo, (1...4_096).contains(edge), !Task.isCancelled,
              let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldAllowFloat: false
        ] as CFDictionary)
    }
}

struct GalleryExportPhotoInspector: View {
    let item: GalleryReviewedExport
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var photo: UIImage?
    @State private var zoomed = false
    @State private var failed = false

    private var isCurrent: Bool {
        model.lock.isUnlocked && model.sharePayload?.items.contains(where: { $0.id == item.id }) == true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if isCurrent, let photo {
                    GalleryZoomImage(image: photo, zoomed: $zoomed)
                } else if failed {
                    ContentUnavailableView("Photo Unavailable", systemImage: "photo",
                        description: Text("Return to the export review and open the copy again."))
                } else {
                    ProgressView("Loading exported photo…")
                }
            }
            .navigationTitle("Exported Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .preferredColorScheme(.dark)
        }
        .task(id: isCurrent) {
            guard isCurrent else { photo = nil; dismiss(); return }
            let image = await item.photoForReview(maximumEdge: 4_096)
            guard !Task.isCancelled, isCurrent else { return }
            photo = image.map { UIImage(cgImage: $0) }
            failed = image == nil
        }
        .onDisappear { photo = nil }
    }
}
