import SwiftUI

struct GalleryRedactionCanvas: View {
    let image: UIImage
    @Binding var masks: [GalleryRedaction]
    @Binding var suggestions: [GalleryRedaction]
    @Binding var selectedID: UUID?
    @Binding var newStyle: GalleryRedactionStyle
    var time = 0.0
    let canUndo: Bool
    let canRedo: Bool
    let undo: () -> Void
    let redo: () -> Void
    var faceToAdjust: UUID?
    var inspectedFrame: GalleryVideoFrameEdit?
    @Binding var followingFrameCount: Int
    let canChangeFollowRange: Bool
    let followInProgress: Bool
    let followMessage: String?
    let correctInspectedRect: (UUID, CGRect, GalleryVideoFrameEdit) -> Bool
    @State private var mode = "draw"
    @State private var zoom = 1.0
    @State private var showsPreciseControls = false
    @State private var pending: CGRect?
    @State private var gestureStart: CGRect?
    @State private var correctionFailed = false
    private var aspect: CGFloat { image.size.width / max(1, image.size.height) }

    var body: some View {
        VStack(spacing: 10) {
            if let inspectedFrame {
                LabeledContent("Frame in original clip", value: GalleryVideoTimelineView.label(time))
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("share.editingInspectedFrame")
                let faces = masks.filter { $0.detectionKind == .face && $0.isOval }
                if faces.count > 1 {
                    Picker("Face to adjust", selection: $selectedID) {
                        Text("Choose a face").tag(UUID?.none)
                        ForEach(Array(faces.enumerated()), id: \.element.id) { index, face in
                            Text("Face \(index + 1)").tag(Optional(face.id))
                        }
                        if let selectedID, !faces.contains(where: { $0.id == selectedID }) {
                            Text("Other area").tag(Optional(selectedID))
                        }
                    }
                    .accessibilityIdentifier("share.adjustFace")
                }
                if faces.contains(where: { $0.id == selectedID }), !inspectedFrame.followingSourceTimes.isEmpty {
                    let available = inspectedFrame.followingSourceTimes.count
                    let counts = Array(Set([3, 5, 12].map { min($0, available) })).sorted()
                    Picker("Apply correction to", selection: $followingFrameCount) {
                        Text("This frame only").tag(0)
                        ForEach(counts, id: \.self) { count in
                            Text(count == 1 ? "Follow next frame" : "Follow next \(count) frames").tag(count)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(!canChangeFollowRange)
                    .accessibilityIdentifier("share.faceCorrectionRange")
                    if followInProgress {
                        ProgressView("Following this face…").font(.footnote)
                    } else if let followMessage {
                        Text(followMessage).font(.footnote).foregroundStyle(.secondary)
                            .accessibilityIdentifier("share.faceCorrectionResult")
                    }
                }
                if let selected = masks.first(where: { $0.id == selectedID }), selected.isOval,
                   !GalleryRedaction.frameBounds.contains(selected.rect(at: time)) {
                    Button("Bring Oval Into Frame") {
                        let rect = selected.rect(at: time)
                        let width = min(1, rect.width), height = min(1, rect.height)
                        let center = rect.intersects(GalleryRedaction.frameBounds)
                            ? CGPoint(x: rect.midX, y: rect.midY) : CGPoint(x: 0.5, y: 0.5)
                        updateSelectedRect(CGRect(x: min(1 - width, max(0, center.x - width / 2)),
                                                  y: min(1 - height, max(0, center.y - height / 2)),
                                                  width: width, height: height))
                    }
                }
            }
            Picker("Redaction tool", selection: $mode) {
                Text("Draw").tag("draw"); Text("Move / resize").tag("move"); Text("Pan").tag("pan")
            }.pickerStyle(.segmented)
            GeometryReader { viewport in
                ScrollView([.horizontal, .vertical]) {
                    GeometryReader { proxy in canvas(size: proxy.size) }
                        .frame(width: viewport.size.width * zoom, height: viewport.size.width * zoom / aspect)
                        .coordinateSpace(name: "galleryCoverCanvas")
                }
                .scrollDisabled(mode != "pan")
            }
            .aspectRatio(aspect, contentMode: .fit).frame(maxHeight: 460).clipped()
            HStack(spacing: 16) {
                Button("Undo", systemImage: "arrow.uturn.backward", action: undo).labelStyle(.iconOnly).disabled(!canUndo)
                Button("Redo", systemImage: "arrow.uturn.forward", action: redo).labelStyle(.iconOnly).disabled(!canRedo)
                Button("Remove Selected Area", systemImage: "trash") { masks.removeAll { $0.id == selectedID }; selectedID = nil }
                    .labelStyle(.iconOnly).disabled(selectedID == nil)
                Text("Zoom").font(.caption)
                Slider(value: $zoom, in: 1...3, step: 0.25).accessibilityLabel("Redaction editor zoom")
            }
            Picker("New Area Style", selection: $newStyle) {
                ForEach(GalleryRedactionStyle.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("share.newRedactionStyle")
            Button(newStyle == .blur ? "Add Blur Area" : "Add Solid Cover", systemImage: "plus.viewfinder") {
                let mask = GalleryRedaction(rect: CGRect(x: 0.375, y: 0.375, width: 0.25, height: 0.25),
                                            referenceTime: time, style: newStyle)
                if addMask(mask) {
                    mode = "move"
                    showsPreciseControls = true
                }
            }
            .buttonStyle(.borderless)
            .disabled(masks.count >= 100)
            .accessibilityIdentifier("share.addRedaction")
            .accessibilityHint("Adds a centered area and opens controls to move or resize it.")
            Text("Blur softens details. A solid cover replaces pixels with black.")
                .font(.caption).foregroundStyle(.secondary)
            if let id = selectedID, masks.contains(where: { $0.id == id }) {
                DisclosureGroup("Selected Area", isExpanded: $showsPreciseControls) {
                    Picker("Style", selection: Binding(get: { masks.first(where: { $0.id == id })?.style ?? .blur }, set: { style in
                        if let index = masks.firstIndex(where: { $0.id == id }) { masks[index].style = style }
                    })) {
                        ForEach(GalleryRedactionStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("share.selectedRedactionStyle")
                    if let mask = masks.first(where: { $0.id == id }), GalleryRedaction.frameBounds.contains(mask.rect(at: time)) {
                        GalleryRectangleAdjustmentView(rect: Binding(get: { masks.first(where: { $0.id == id })?.rect(at: time) ?? .zero },
                                                                    set: updateSelectedRect), title: "Redaction area")
                    }
                }
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 8)
        .onChange(of: inspectedFrame, initial: true) { _, frame in
            if frame != nil && !masks.isEmpty { mode = "move"; showsPreciseControls = true }
        }
        .alert("Frame Adjustment Unavailable", isPresented: $correctionFailed) {
            Button("OK") {}
        } message: {
            Text("This track could not hold another frame adjustment. Undo a change or remove an unused keyframe and try again.")
        }
        .onChange(of: faceToAdjust, initial: true) { _, face in
            if let face, face == selectedID {
                mode = "move"
                showsPreciseControls = true
            }
        }
        .onChange(of: mode) { _, _ in pending = nil; gestureStart = nil }
        .onChange(of: time) { _, _ in pending = nil; gestureStart = nil }
    }

    private func canvas(size: CGSize) -> some View {
        let visibleMasks = masks.map(previewMask).filter { !$0.visibleRect(at: time).isEmpty }
        let solidMasks = visibleMasks.filter { $0.style == .solid }
        return ZStack(alignment: .topLeading) {
            Image(uiImage: image).resizable().scaledToFit().accessibilityHidden(true)
                .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .named("galleryCoverCanvas"))
                    .onChanged { value in if mode == "draw" { pending = normalized(value, size: size) } }
                    .onEnded { value in
                        if mode == "draw", let rect = normalized(value, size: size) {
                            addMask(GalleryRedaction(rect: rect, referenceTime: time, style: newStyle))
                        }
                        pending = nil
                    })
            ForEach(suggestions) { suggestion in
                let rect = suggestion.rect
                let shape = GalleryRedactionPreviewShape(mask: suggestion)
                Button {
                    var accepted = suggestion
                    accepted.referenceTime = time
                    accepted.style = newStyle
                    if addMask(accepted) { suggestions.removeAll { $0.id == accepted.id } }
                } label: {
                    shape.stroke(.yellow, style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
                        .contentShape(shape)
                }
                .buttonStyle(.plain).frame(width: rect.width * size.width, height: rect.height * size.height)
                .position(x: rect.midX * size.width, y: rect.midY * size.height)
                .accessibilityLabel("Accept suggested sensitive area")
                .accessibilityValue(shape.accessibilityValue)
            }
            ForEach(visibleMasks.filter { $0.style == .blur } + solidMasks) { mask in
                let selected = mask.id == selectedID
                let rect = mask.rect(at: time)
                let shape = GalleryRedactionPreviewShape(mask: mask, time: time)
                redactionPreview(mask, canvasSize: size, solidMasks: solidMasks)
                    .clipShape(shape, style: FillStyle(antialiased: false))
                    .overlay { if selected { shape.stroke(.white, lineWidth: 2) } }
                    .frame(width: rect.width * size.width, height: rect.height * size.height)
                    .contentShape(shape)
                    .position(x: rect.midX * size.width, y: rect.midY * size.height)
                    .onTapGesture { selectedID = mask.id; mode = "move" }
                    .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("galleryCoverCanvas"))
                        .onChanged { value in
                            guard mode == "move" else { return }
                            if gestureStart == nil { selectedID = mask.id; gestureStart = mask.rect(at: time) }
                            guard let start = gestureStart, start.width <= 1, start.height <= 1 else { return }
                            pending = CGRect(x: min(1 - start.width, max(0, start.minX + value.translation.width / size.width)),
                                y: min(1 - start.height, max(0, start.minY + value.translation.height / size.height)), width: start.width, height: start.height)
                        }.onEnded { _ in commitPending() })
                    .accessibilityElement().accessibilityLabel(mask.style.title)
                    .accessibilityValue(shape.accessibilityValue)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { selectedID = mask.id; mode = "move" }
                if selected && mode == "move" && GalleryRedaction.frameBounds.contains(rect) {
                    Circle().fill(.white).overlay { Image(systemName: "arrow.up.left.and.arrow.down.right").font(.caption2).foregroundStyle(.black) }
                        .frame(width: 44, height: 44).contentShape(Rectangle()).position(x: rect.maxX * size.width, y: rect.maxY * size.height)
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("galleryCoverCanvas"))
                            .onChanged { value in
                                if gestureStart == nil { gestureStart = mask.rect(at: time) }
                                guard let start = gestureStart else { return }
                                pending = CGRect(x: start.minX, y: start.minY,
                                    width: min(1 - start.minX, max(0.01, start.width + value.translation.width / size.width)),
                                    height: min(1 - start.minY, max(0.01, start.height + value.translation.height / size.height)))
                            }.onEnded { _ in commitPending() })
                        .accessibilityLabel("Resize selected area")
                        .zIndex(1)
                }
            }
            if mode == "draw", let pending {
                Rectangle().stroke(.white, lineWidth: 2).frame(width: pending.width * size.width, height: pending.height * size.height)
                    .position(x: pending.midX * size.width, y: pending.midY * size.height).allowsHitTesting(false)
            }
        }
        .clipped()
    }

    private func previewMask(for mask: GalleryRedaction) -> GalleryRedaction {
        guard mask.id == selectedID, mode == "move", let pending else { return mask }
        var preview = mask
        preview.ovalAxes = mask.ovalAxes(at: time)
        preview.keyframes = []
        preview.rect = pending
        return preview
    }

    @ViewBuilder
    private func redactionPreview(_ mask: GalleryRedaction, canvasSize: CGSize, solidMasks: [GalleryRedaction]) -> some View {
        if mask.style == .solid {
            Rectangle().fill(.black)
        } else {
            let full = mask.rect(at: time)
            let visible = mask.visibleRect(at: time)
            GalleryBlurRegion(image: image, rect: visible, time: time, canvasSize: canvasSize, solidMasks: solidMasks)
                .frame(width: visible.width * canvasSize.width, height: visible.height * canvasSize.height)
                .offset(x: (visible.minX - full.minX) * canvasSize.width, y: (visible.minY - full.minY) * canvasSize.height)
                .frame(width: full.width * canvasSize.width, height: full.height * canvasSize.height, alignment: .topLeading)
        }
    }

    @discardableResult
    private func addMask(_ mask: GalleryRedaction) -> Bool {
        guard masks.count < 100, mask.isValid else { return false }
        masks.append(mask)
        selectedID = mask.id
        return true
    }

    private func commitPending() {
        if let pending { updateSelectedRect(pending) }
        pending = nil; gestureStart = nil
    }

    private func updateSelectedRect(_ rect: CGRect) {
        guard let index = masks.firstIndex(where: { $0.id == selectedID }) else { return }
        if let inspectedFrame {
            if !correctInspectedRect(masks[index].id, rect, inspectedFrame) { correctionFailed = true }
            return
        }
        masks[index].setRect(rect, at: time)
    }
    private func normalized(_ value: DragGesture.Value, size: CGSize) -> CGRect? {
        guard size.width > 0, size.height > 0 else { return nil }
        let x = min(1, max(0, value.startLocation.x / size.width)), y = min(1, max(0, value.startLocation.y / size.height))
        let endX = min(1, max(0, value.location.x / size.width)), endY = min(1, max(0, value.location.y / size.height))
        let rect = CGRect(x: min(x, endX), y: min(y, endY), width: abs(endX - x), height: abs(endY - y))
        return rect.width > 0.005 && rect.height > 0.005 ? rect : nil
    }
}

private struct GalleryRedactionPreviewShape: Shape {
    let mask: GalleryRedaction
    var time: Double? = nil

    var accessibilityValue: Text {
        if mask.isOval { return Text("Oval") }
        return mask.hasShape ? Text("Detected outline") : Text("Rectangle")
    }

    func path(in rect: CGRect) -> Path {
        guard let path = mask.shapePath(in: rect, at: time) else { return Path(rect) }
        return Path(path)
    }
}

private struct GalleryBlurRegion: View {
    let image: UIImage
    let rect: CGRect
    let time: Double
    let canvasSize: CGSize
    let solidMasks: [GalleryRedaction]
    @State private var rendered: RenderedRegion?
    private struct Input: Equatable { let image: ObjectIdentifier; let rect: CGRect; let time: Double; let solidMasks: [GalleryRedaction] }
    private struct RenderedRegion { let input: Input; let image: UIImage }

    var body: some View {
        let width = image.cgImage?.width ?? 0
        let height = image.cgImage?.height ?? 0
        let pixels = GalleryRedaction(rect: rect).pixelRect(width: width, height: height)
        let overlappingSolids = solidMasks.filter { !$0.pixelRect(width: width, height: height, time: time).intersection(pixels).isEmpty }
        let input = Input(image: ObjectIdentifier(image), rect: rect, time: time, solidMasks: overlappingSolids)
        return Group {
            if let rendered, rendered.input == input {
                Image(uiImage: rendered.image).resizable()
            } else if !overlappingSolids.isEmpty {
                Rectangle().fill(.black)
            } else {
                Image(uiImage: image).resizable().frame(width: canvasSize.width, height: canvasSize.height)
                    .offset(x: -rect.minX * canvasSize.width, y: -rect.minY * canvasSize.height)
                    .frame(width: rect.width * canvasSize.width, height: rect.height * canvasSize.height, alignment: .topLeading)
                    .clipped().blur(radius: 24, opaque: true)
            }
        }
        .clipped()
        .task(id: input) {
            rendered = nil
            guard let source = image.cgImage, GalleryRedaction(rect: rect).isValid else { return }
            let worker = Task.detached(priority: .userInitiated) {
                try GalleryBlur.region(in: source, pixels: pixels, excluding: overlappingSolids, at: time)
            }
            do {
                let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled else { return }
                rendered = RenderedRegion(input: input, image: UIImage(cgImage: result))
            } catch { }
        }
        .onDisappear { rendered = nil }
    }
}
