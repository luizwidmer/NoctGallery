import SwiftUI
import UIKit

struct GalleryFullscreenViewer: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    let items: [PhotoAssetRecord]
    @State var selectedID: String
    @State private var image: UIImage?
    @State private var zoomed = false
    @State private var controlsHidden = false
    @State private var error: String?
    @State private var showsInfo = false
    @State private var showsEditor = false
    @State private var confirmsDelete = false
    private var visibleItems: [PhotoAssetRecord] {
        let library = items.first?.source == .photos ? model.assets : model.privateAssets
        let current = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return items.compactMap { current[$0.id] }
    }
    private var editedRecipe: GalleryPhotoEdits? { model.organization.items[selectedID]?.photoEdits }

    var body: some View {
        let sequence = visibleItems
        let index = sequence.firstIndex { $0.id == selectedID }
        let asset = index.map { sequence[$0] }
        let hidden = controlsHidden && asset?.kind == .photo && error == nil
        return NavigationStack {
            Group {
                if let asset, let index {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        if asset.kind == .video { GalleryVideoPlayer(asset: asset).id(asset.id) }
                        else if let image {
                            GalleryZoomImage(image: image, zoomed: $zoomed,
                                             controlActionTitle: hidden ? "Show Viewer Controls" : "Hide Viewer Controls",
                                             onToggleControls: { controlsHidden.toggle() }).id(asset.id)
                        }
                        else if let error { Text(error).foregroundStyle(.white).padding() }
                        else if hidden {
                            Button { controlsHidden = false } label: {
                                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                            }.accessibilityLabel("Show Viewer Controls")
                        } else { ProgressView().tint(.white) }
                    }
                    .simultaneousGesture(DragGesture(minimumDistance: 45).onEnded { value in
                        guard !zoomed, abs(value.translation.width) > abs(value.translation.height) * 1.5 else { return }
                        navigate(value.translation.width < 0 ? 1 : -1, from: index, in: sequence)
                    })
                    .safeAreaInset(edge: .bottom) {
                        if !hidden { controls(asset, nearby: sequence[max(0, index - 10)..<min(sequence.count, index + 11)]) }
                    }
                } else { ProgressView().tint(.white) }
            }
            .background(.black)
            .navigationTitle(index.map { "\($0 + 1) of \(sequence.count)" } ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let index {
                        Button("Previous", systemImage: "chevron.left") { navigate(-1, from: index, in: sequence) }.disabled(index == 0)
                        Button("Next", systemImage: "chevron.right") { navigate(1, from: index, in: sequence) }.disabled(index >= sequence.count - 1)
                    }
                }
            }
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbarBackground(.black, for: .navigationBar)
            .toolbarVisibility(hidden ? .hidden : .visible, for: .navigationBar)
            .statusBarHidden(hidden)
            .task(id: LoadInput(id: asset?.id, modified: asset?.modificationDate, recipe: editedRecipe)) {
                image = nil; error = nil; zoomed = false
                guard let asset, asset.kind == .photo else { return }
                do {
                    let loaded = try await model.shareEditorImage(for: asset, photoEdits: editedRecipe, maximumDimension: 4_096)
                    if !Task.isCancelled, selectedID == asset.id { image = loaded }
                } catch { if !Task.isCancelled, selectedID == asset.id { self.error = error.localizedDescription } }
            }
            .onChange(of: sequence.map(\.id), initial: true) { previous, current in
                guard let id = Self.selection(afterUpdating: previous, to: current, selected: selectedID) else { dismiss(); return }
                select(id)
            }
            .onChange(of: model.privateGeneration) { _, _ in image = nil; dismiss() }
            .onAppear { model.fullscreenPresented = true }
            .onDisappear { image = nil; model.fullscreenPresented = false }
            .sheet(isPresented: $showsInfo) {
                if let asset { NavigationStack { AssetDetailView(asset: asset, sequence: sequence, isViewerInformation: true)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsInfo = false } } } } }
            }
            .sheet(isPresented: $showsEditor) { if let asset { GalleryPhotoEditorView(asset: asset) } }
            .sheet(item: $model.shareRequest, onDismiss: model.finishShare) { GalleryShareFlowView(request: $0) }
            .confirmationDialog(model.organization.recentlyDeletedEnabled == true ? "Move this item to Recently Deleted?" : "Permanently delete this item?", isPresented: $confirmsDelete, titleVisibility: .visible) {
                Button(model.organization.recentlyDeletedEnabled == true ? "Move to Recently Deleted" : "Delete Permanently", role: .destructive) {
                    if let asset { Task { await model.deletePrivate(asset) } }
                }
            } message: { Text(model.organization.recentlyDeletedEnabled == true ? "You can restore it for seven days. Photos originals are unaffected." : "This cannot be undone. Photos originals are unaffected.") }
        }
    }
    private struct LoadInput: Equatable { let id: String?; let modified: Date?; let recipe: GalleryPhotoEdits? }
    private func controls(_ asset: PhotoAssetRecord, nearby: ArraySlice<PhotoAssetRecord>) -> some View {
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 6) {
                        ForEach(nearby) { item in
                            Button { select(item.id) } label: {
                                PhotoThumbnailView(asset: item, targetSize: CGSize(width: 140, height: 140))
                                    .frame(width: 56, height: 56).clipped().clipShape(RoundedRectangle(cornerRadius: 8))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(item.id == selectedID ? Color.white : Color.clear, lineWidth: 3))
                            }.id(item.id).accessibilityLabel("\(item.mediaTitle) from \(item.dateLabel)")
                                .accessibilityAddTraits(item.id == selectedID ? .isSelected : [])
                        }
                    }.padding(.horizontal, 16).padding(.vertical, 4)
                }.frame(height: 66)
                    .onChange(of: selectedID, initial: true) { _, id in proxy.scrollTo(id, anchor: .center) }
            }
            Text(asset.dateLabel).font(.caption).foregroundStyle(.white.opacity(0.8)).lineLimit(2)
            HStack {
                if asset.source == .privateLibrary {
                    action(model.organization.items[asset.id]?.favorite == true ? "Remove Favorite" : "Favorite", model.organization.items[asset.id]?.favorite == true ? "heart.fill" : "heart") {
                        Task { await model.organize([asset.id], edit: .favorite(!(model.organization.items[asset.id]?.favorite ?? false))) }
                    }
                    if asset.kind == .photo { action("Edit Photo", "slider.horizontal.3") { showsEditor = true } }
                }
                action("Prepare to Share", "square.and.arrow.up") { model.beginShare([asset], profile: asset.decoyProfile) }
                action("Information", "info.circle") { showsInfo = true }
                if asset.source == .privateLibrary { action("Delete Item", "trash") { confirmsDelete = true } }
            }.disabled(model.isProcessing || model.isOrganizing)
        }.padding(.bottom, 8).background(.black)
    }
    private func action(_ label: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: icon).font(.title3).frame(maxWidth: .infinity, minHeight: 44) }
            .foregroundStyle(.white).accessibilityLabel(label)
    }
    private func select(_ id: String) {
        guard id != selectedID else { return }
        image = nil; error = nil; selectedID = id; zoomed = false
    }
    private func navigate(_ offset: Int, from index: Int, in sequence: [PhotoAssetRecord]) {
        let next = index + offset
        if sequence.indices.contains(next) { select(sequence[next].id) }
    }

    static func selection(afterUpdating previous: [String], to current: [String], selected: String) -> String? {
        guard !current.isEmpty else { return nil }
        if current.contains(selected) { return selected }
        guard let index = previous.firstIndex(of: selected) else { return current.first }
        let remaining = Set(current)
        for distance in 1..<previous.count {
            let next = index + distance, prior = index - distance
            if next < previous.count, remaining.contains(previous[next]) { return previous[next] }
            if prior >= 0, remaining.contains(previous[prior]) { return previous[prior] }
        }
        return current[min(index, current.count - 1)]
    }
}

struct GalleryZoomImage: UIViewRepresentable {
    let image: UIImage
    @Binding var zoomed: Bool
    var preservesZoomOnFrameChange = false
    var imageLabel = "Photo"
    var controlActionTitle: String?
    var onToggleControls: (() -> Void)?
    func makeCoordinator() -> Coordinator { Coordinator(zoomed: $zoomed) }
    func makeUIView(context: Context) -> ZoomView {
        let view = ZoomView()
        view.delegate = context.coordinator
        view.imageView.image = image
        let doubleTap = UITapGestureRecognizer(target: view, action: #selector(ZoomView.doubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        view.addGestureRecognizer(doubleTap)
        if onToggleControls != nil {
            let singleTap = UITapGestureRecognizer(target: view, action: #selector(ZoomView.toggleControls))
            singleTap.require(toFail: doubleTap)
            view.addGestureRecognizer(singleTap)
        }
        view.isAccessibilityElement = true
        view.accessibilityLabel = imageLabel
        view.accessibilityTraits = [.image, .button]
        return view
    }
    func updateUIView(_ view: ZoomView, context: Context) {
        context.coordinator.zoomed = $zoomed
        view.onToggleControls = onToggleControls
        view.controlActionTitle = controlActionTitle
        view.accessibilityLabel = imageLabel
        view.updateImage(image, preservingZoom: preservesZoomOnFrameChange)
    }
    static func dismantleUIView(_ view: ZoomView, coordinator: Coordinator) {
        view.imageView.image = nil; view.delegate = nil; view.onToggleControls = nil
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        var zoomed: Binding<Bool>
        init(zoomed: Binding<Bool>) { self.zoomed = zoomed }
        func viewForZooming(in view: UIScrollView) -> UIView? { (view as? ZoomView)?.imageView }
        func scrollViewDidZoom(_ view: UIScrollView) {
            guard let view = view as? ZoomView else { return }
            if !view.isResizing, zoomed.wrappedValue != (view.zoomScale > 1.01) { zoomed.wrappedValue = view.zoomScale > 1.01 }
            view.centerImage()
        }
    }

    final class ZoomView: UIScrollView {
        let imageView = UIImageView()
        private var lastSize = CGSize.zero
        private(set) var isResizing = false
        var controlActionTitle: String?
        var onToggleControls: (() -> Void)?

        override var accessibilityHint: String? {
            get { controlActionTitle ?? "Zoom in or out." }
            set { super.accessibilityHint = newValue }
        }
        override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
            get {
                var actions = [UIAccessibilityCustomAction(name: zoomScale > 1.01 ? "Zoom Out" : "Zoom In",
                                                          target: self, selector: #selector(zoomAtCenter))]
                if let controlActionTitle, onToggleControls != nil {
                    actions.append(UIAccessibilityCustomAction(name: controlActionTitle, target: self, selector: #selector(activateControls)))
                }
                return actions
            }
            set { super.accessibilityCustomActions = newValue }
        }
        override func accessibilityActivate() -> Bool {
            onToggleControls == nil ? zoomAtCenter() : activateControls()
        }
        @objc func toggleControls() { onToggleControls?() }
        @objc private func activateControls() -> Bool {
            guard let onToggleControls else { return false }
            onToggleControls()
            return true
        }
        @objc func doubleTap(_ tap: UITapGestureRecognizer) { toggleZoom(at: tap.location(in: imageView)) }
        @objc private func zoomAtCenter() -> Bool {
            toggleZoom(at: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: imageView))
            return true
        }
        private func toggleZoom(at point: CGPoint) {
            if zoomScale > 1.01 { setZoomScale(1, animated: true); return }
            let width = bounds.width / 3, height = bounds.height / 3
            zoom(to: CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height), animated: true)
        }
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black; minimumZoomScale = 1; maximumZoomScale = 6
            showsHorizontalScrollIndicator = false; showsVerticalScrollIndicator = false
            imageView.contentMode = .scaleAspectFit; addSubview(imageView)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        func updateImage(_ image: UIImage, preservingZoom: Bool = false) {
            guard imageView.image !== image else { return }
            let sameDimensions = imageView.image?.size == image.size
            imageView.image = image
            if preservingZoom && sameDimensions { return }
            lastSize = .zero
            setNeedsLayout()
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            if !isResizing, bounds.size != lastSize, let image = imageView.image, bounds.width > 0, bounds.height > 0 {
                let oldSize = imageView.frame.size
                let previousZoom = lastSize == .zero ? 1 : zoomScale
                let focus = CGPoint(x: (contentOffset.x + lastSize.width / 2) / max(1, oldSize.width),
                                    y: (contentOffset.y + lastSize.height / 2) / max(1, oldSize.height))
                isResizing = true
                lastSize = bounds.size
                setZoomScale(1, animated: false)
                let scale = min(bounds.width / image.size.width, bounds.height / image.size.height)
                imageView.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * scale, height: image.size.height * scale))
                contentSize = imageView.frame.size
                if previousZoom > 1.01 {
                    setZoomScale(previousZoom, animated: false)
                    centerImage()
                    let x = min(contentSize.width - bounds.width, focus.x * contentSize.width - bounds.width / 2)
                    let y = min(contentSize.height - bounds.height, focus.y * contentSize.height - bounds.height / 2)
                    contentOffset = CGPoint(x: max(-contentInset.left, x), y: max(-contentInset.top, y))
                }
                isResizing = false
            }
            centerImage()
        }
        func centerImage() {
            contentInset = UIEdgeInsets(top: max(0, (bounds.height - contentSize.height) / 2), left: max(0, (bounds.width - contentSize.width) / 2),
                bottom: 0, right: 0)
        }
    }
}
