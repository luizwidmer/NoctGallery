import AVKit
import ImageIO
import SwiftUI

struct GalleryShareFlowView: View {
    @EnvironmentObject private var model: GalleryViewModel
    let request: GalleryShareRequest
    @State private var selectedItem = 0
    @State private var itemDrafts: [String: ItemDraft] = [:]
    @State private var edits = GalleryShareEdits()
    @State private var profile: SyntheticMetadataProfile?
    @State private var image: UIImage?
    @State private var previewFrameTime: Double?
    @State private var previewWorker: Task<UIImage, Error>?
    @State private var suggestions: [GalleryRedaction] = []
    @State private var showsMetadata = false
    @State private var detectionAction: DetectionAction?
    @State private var detectionTask: Task<[GalleryRedaction], Error>?
    @State private var detectionID = UUID()
    @State private var detectionOptions = GalleryDetectionOptions(text: .sensitive)
    @State private var redactionStyle: GalleryRedactionStyle = .blur
    @State private var suggestionStatus: String?
    @State private var frameTime = 0.0
    @State private var frameRevision = 0
    @State private var previewError: String?
    @State private var selectedExport = 0
    @State private var readyExportID: UUID?
    @State private var reviewChecklist = GalleryShareReviewChecklist()
    @State private var shareToPresent: SharePayload?
    @State private var selectedCover: UUID?
    @State private var trackingAction: TrackingAction?
    @State private var trackingStatus: String?
    @State private var faceReview = GalleryFaceTrackingReview()
    @State private var revealRedactionCanvas = false
    @State private var faceForManualAdjustment: UUID?
    @State private var inspectedFrame: GalleryVideoFrameEdit?
    @State private var inspectedExportTime = CMTime.zero
    @State private var inspectedTiming: [Double] = []
    @State private var followingFrameCount = 0
    @State private var followTask: Task<Void, Never>?
    @State private var followMessage: String?
    @State private var appliedFollow: (base: GalleryRedaction, result: GalleryRedaction)?
    @State private var frameUnavailable = false
    @State private var trackingWork: Task<Void, Never>?
    @State private var trackingID = UUID()
    @State private var pastRedactions: [[GalleryRedaction]] = []
    @State private var futureRedactions: [[GalleryRedaction]] = []
    @State private var loadedDefaults = false
    @State private var outputFormat = GalleryOutputFormat.heic.rawValue
    @State private var maximumDimension = 4_096
    @State private var quality = 0.9
    @State private var videoMaximumEdge: Int
    @State private var videoMaximumFrameRate: Int
    @State private var removeBatchAudio: Bool
    @State private var namesPreset = false
    @State private var presetName = ""
    @State private var silenceStart = 0.0
    @State private var silenceEnd = 1.0

    private struct ItemDraft {
        var edits = GalleryShareEdits()
        var frameTime = 0.0
        var selectedCover: UUID?
        var trackingStatus: String?
        var faceReview = GalleryFaceTrackingReview()
        var silenceStart = 0.0
        var silenceEnd = 1.0
    }

    private enum DetectionAction: Equatable {
        case suggest
        case automatic
    }

    private enum TrackingAction {
        case selectedArea
        case faceOvals

        var progressTitle: String {
            switch self {
            case .selectedArea: "Tracking selected area…"
            case .faceOvals: "Tracking face position and tilt…"
            }
        }
    }

    private var redactions: [GalleryRedaction] {
        get { edits.redactions }
        nonmutating set {
            guard newValue != redactions else { return }
            pastRedactions.append(redactions)
            if pastRedactions.count > 100 { pastRedactions.removeFirst() }
            futureRedactions = []
            restoreRedactions(newValue)
        }
    }

    private var tracking: Bool { trackingAction != nil || followTask != nil }
    private var videoTiming: [Double] { [edits.trimStart, edits.trimEnd ?? asset.duration, Double(videoMaximumFrameRate)] }
    private var faceOvals: [GalleryRedaction] {
        edits.redactions.filter { $0.detectionKind == .face && $0.isOval }
    }

    private var frameAtPlayhead: GalleryVideoFrameEdit? {
        inspectedFrame?.sourceTime.seconds == frameTime ? inspectedFrame : nil
    }

    private var canStartDetection: Bool {
        detectionAction == nil && !tracking && detectionOptions.hasDetectors
            && edits.redactions.count < 100 && previewFrameTime == frameTime
    }

    init(request: GalleryShareRequest, initialEdits: GalleryShareEdits = .init()) {
        self.request = request
        _profile = State(initialValue: request.profile)
        _edits = State(initialValue: initialEdits)
        _videoMaximumEdge = State(initialValue: initialEdits.videoMaximumEdge)
        _videoMaximumFrameRate = State(initialValue: initialEdits.videoMaximumFrameRate)
        _removeBatchAudio = State(initialValue: request.assets.count > 1 && initialEdits.removeAudio)
    }

    private var asset: PhotoAssetRecord { request.assets[selectedItem] }
    private var isSingle: Bool { request.assets.count == 1 }
    private var includesVideo: Bool { request.assets.contains { $0.kind == .video } }
    private var outputsMuted: Bool { isSingle ? edits.removeAudio : removeBatchAudio }
    private var sharedEdits: GalleryShareEdits {
        GalleryShareEdits(removeAudio: !isSingle && removeBatchAudio,
                          videoMaximumEdge: videoMaximumEdge, videoMaximumFrameRate: videoMaximumFrameRate)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let payload = model.sharePayload { review(payload) }
                else { editor }
            }
            .navigationTitle(model.sharePayload == nil ? "Prepare Share" : "Review Export")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { model.finishShare() }
                }
            }
        }
        .sheet(isPresented: $showsMetadata) {
            MetadataEditorView(profile: profile ?? MetadataForge.randomProfile(),
                               mediaKind: request.assets.contains { $0.kind == .photo } ? .photo : .video,
                               actionTitle: "Use Metadata") { profile = $0 }
        }
        .sheet(item: $shareToPresent) { payload in
            if model.sharePayload?.id == payload.id, reviewChecklist.canShare(payload) {
                ShareSheet(urls: payload.items.map(\.url)) { shareToPresent = nil }
                    .presentationDetents([.medium, .large])
            }
        }
        .task(id: frameRevision) {
            cancelDetection()
            if !loadedDefaults {
                outputFormat = model.shareOutputFormat; maximumDimension = model.shareMaximumDimension; quality = model.shareLossyQuality
                if asset.kind == .photo, edits.photoEdits == nil { edits.photoEdits = model.organization.items[asset.id]?.photoEdits }
                loadedDefaults = true
            }
            guard model.sharePayload == nil else { return }
            let previewAsset = asset
            let revision = frameRevision
            let time = frameTime
            let exactTime = frameAtPlayhead?.sourceTime
            let photoEdits = edits.photoEdits
            image = nil
            previewFrameTime = nil
            previewError = nil
            // Let cancelled decoding finish before starting another large image or video frame.
            let previous = previewWorker
            previous?.cancel()
            let worker = Task {
                _ = try? await previous?.value
                try Task.checkCancellation()
                return try await model.shareEditorImage(for: previewAsset, time: time, photoEdits: photoEdits,
                                                        exactVideoTime: exactTime)
            }
            previewWorker = worker
            defer { if frameRevision == revision { previewWorker = nil } }
            do {
                let loaded = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                guard !Task.isCancelled, frameRevision == revision, model.sharePayload == nil else { return }
                image = loaded
                previewFrameTime = time
            } catch {
                if !Task.isCancelled, !(error is CancellationError), frameRevision == revision, model.sharePayload == nil {
                    previewError = error.localizedDescription
                }
            }
        }
        .onChange(of: detectionOptions) { _, _ in cancelDetection() }
        .onChange(of: frameTime) { _, time in
            cancelDetection()
            if let inspectedFrame, time != inspectedFrame.sourceTime.seconds { self.inspectedFrame = nil }
        }
        .onChange(of: inspectedFrame) { _, _ in resetFaceFollow() }
        .onChange(of: selectedCover) { _, selected in
            resetFaceFollow()
            if selected != faceForManualAdjustment { faceForManualAdjustment = nil }
        }
        .onChange(of: videoTiming) { _, timing in
            if inspectedFrame != nil && inspectedTiming != timing { inspectedFrame = nil }
        }
        .onChange(of: [edits.trimStart, edits.trimEnd ?? asset.duration]) { _, _ in
            if faceReview.clearIfTrimChanged(start: edits.trimStart, end: edits.trimEnd ?? asset.duration) {
                trackingStatus = nil
                if inspectedFrame == nil { revealRedactionCanvas = false }
                faceForManualAdjustment = nil
            }
        }
        .onChange(of: redactionStyle) { _, _ in
            if detectionAction == .automatic { cancelDetection() }
        }
        .onChange(of: model.sharePayload?.id) { _, current in
            reviewChecklist = .init()
            selectedExport = inspectedFrame == nil ? 0 :
                (model.sharePayload?.items.firstIndex(where: { $0.sourceID == asset.id }) ?? 0)
            if current == nil { frameRevision += 1 }
            else { cancelDetection(); cancelTracking(); previewWorker?.cancel(); image = nil }
        }
        .onDisappear { cancelDetection(); cancelTracking(); previewWorker?.cancel(); image = nil }
        .alert("Frame Unavailable", isPresented: $frameUnavailable) {
            Button("OK") {}
        } message: {
            Text("Gallery couldn’t match this exported frame to the editable clip. You can return with Back to Edits.")
        }
        .alert("Save Sharing Preset", isPresented: $namesPreset) {
            TextField("Preset name", text: $presetName)
            Button("Cancel", role: .cancel) { }
            Button("Save") {
                model.saveSharingPreset(.init(name: presetName.trimmingCharacters(in: .whitespacesAndNewlines), format: GalleryOutputFormat(rawValue: outputFormat) ?? .heic,
                    maximumDimension: maximumDimension, quality: quality, videoMaximumEdge: videoMaximumEdge,
                    videoMaximumFrameRate: videoMaximumFrameRate, removeAudio: outputsMuted, metadata: profile))
            }.disabled(!GalleryOrganization.validName(presetName.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
    }

    private var editor: some View {
        ScrollViewReader { scroll in
            editorForm
                .onChange(of: revealRedactionCanvas, initial: true) { _, _ in scrollToCanvas(using: scroll) }
                .onChange(of: previewFrameTime) { _, _ in scrollToCanvas(using: scroll) }
        }
    }

    private var editorForm: some View {
        Form {
            if !isSingle { batchItemNavigation }
            itemEditor
            Section("Share metadata") {
                LabeledContent("Mode", value: profile?.displayName ?? "Remove source metadata")
                if profile != nil { Button("Remove Metadata") { profile = nil } }
                if !model.presets.isEmpty {
                    Menu("Use Saved Preset", systemImage: "square.stack") {
                        ForEach(model.presets) { preset in
                            Button(preset.name) { profile = preset.profile }
                        }
                    }
                }
                Button("Customize Metadata", systemImage: "slider.horizontal.3") { showsMetadata = true }
                if !isSingle { Text("Metadata settings apply to every copy.").font(.footnote).foregroundStyle(.secondary) }
            }
            outputSettings
        }
        .disabled(model.isProcessing)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                if let error = model.errorMessage { Text(error).font(.footnote).foregroundStyle(.red) }
                if model.isProcessing {
                    ProgressView(model.processingMessage ?? "Preparing…").frame(maxWidth: .infinity)
                } else {
                    Button(action: prepare) {
                        Label("Prepare Preview", systemImage: "eye").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityIdentifier("share.preparePreview")
                    .disabled(tracking || detectionAction == .automatic)
                }
            }.padding(.horizontal, 16).padding(.vertical, 10).background(.regularMaterial)
        }
    }

    private var batchItemNavigation: some View {
        Section {
            itemNavigation(index: selectedItem, count: request.assets.count, change: selectItem) {
                ForEach(request.assets.indices, id: \.self) { index in
                    let source = request.assets[index]
                    Button {
                        selectItem(index)
                    } label: {
                        let title = "\(index + 1). \(source.mediaTitle)"
                        if index == selectedItem { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                }
            }
            LabeledContent(asset.mediaTitle, value: asset.dateLabel)
            if let editsSummary = editsSummary(for: edits) {
                Text(editsSummary).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Edit items individually")
        }
    }

    @ViewBuilder private var itemEditor: some View {
        Section {
            if let image {
                detectionControls
                GalleryRedactionCanvas(image: image, masks: Binding(get: { redactions }, set: { redactions = $0 }),
                                       suggestions: $suggestions, selectedID: $selectedCover, newStyle: $redactionStyle,
                                       time: frameTime, canUndo: !pastRedactions.isEmpty, canRedo: !futureRedactions.isEmpty,
                                       undo: undoRedactionChange, redo: redoRedactionChange,
                                       faceToAdjust: faceForManualAdjustment, inspectedFrame: frameAtPlayhead,
                                       followingFrameCount: Binding(get: { followingFrameCount }, set: changeFollowRange),
                                       canChangeFollowRange: trackingAction == nil && detectionAction == nil,
                                       followInProgress: followTask != nil, followMessage: followMessage,
                                       correctInspectedRect: correctInspectedRect)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    .id("redactionCanvas")
                if !edits.redactions.isEmpty {
                    Button("Clear Redactions", role: .destructive) {
                        cancelDetection()
                        cancelTracking()
                        trackingStatus = nil
                        redactions = []
                    }
                }
                if !suggestions.isEmpty {
                    Text("Tap a dotted area to accept it, or accept all detected areas.")
                        .font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        Button("Accept All Suggested Areas") {
                            let accepted = suggestions.prefix(100 - edits.redactions.count).map { value in
                                var area = value
                                area.referenceTime = frameTime
                                area.style = redactionStyle
                                return area
                            }
                            redactions.append(contentsOf: accepted)
                            suggestions.removeAll { value in accepted.contains { $0.id == value.id } }
                            selectedCover = accepted.last?.id
                        }.disabled(edits.redactions.count >= 100)
                        Spacer()
                        Button("Dismiss") { suggestions = []; suggestionStatus = nil }
                    }
                    .buttonStyle(.borderless)
                }
                DisclosureGroup("Detection Options") {
                    Toggle("Faces", isOn: $detectionOptions.faces)
                    Picker("Text", selection: $detectionOptions.text) {
                        ForEach(GalleryDetectionOptions.TextMode.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("QR & barcodes", isOn: $detectionOptions.codes)
                    Toggle("Documents", isOn: $detectionOptions.documents)
                    Picker("Sensitivity", selection: $detectionOptions.sensitivity) {
                        ForEach(GalleryDetectionOptions.Sensitivity.allCases) { Text($0.title).tag($0) }
                    }
                    Text("Sensitive text looks for contact details, numbers and document labels. Thorough scanning may suggest more areas.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let previewError {
                Text(previewError).foregroundStyle(.secondary)
            } else { ProgressView("Loading preview…") }
        } header: { Text("Redact sensitive details") }
        if asset.kind == .video, asset.duration >= 0.1 {
            Section("Video") {
                GalleryVideoTimelineView(asset: asset, time: $frameTime, edits: $edits, selectedID: selectedCover) {
                    image = nil
                    frameRevision += 1
                }
                .id(asset.id)
                DisclosureGroup("Precise Trim Times") {
                    LabeledContent("Start", value: timeLabel(edits.trimStart))
                    Slider(value: $edits.trimStart, in: 0...max(0.001, (edits.trimEnd ?? asset.duration) - 0.1))
                        .accessibilityLabel("Trim start")
                    LabeledContent("End", value: timeLabel(edits.trimEnd ?? asset.duration))
                    Slider(value: Binding(get: { edits.trimEnd ?? asset.duration }, set: { edits.trimEnd = $0 }),
                           in: min(edits.trimStart + 0.1, asset.duration)...asset.duration)
                        .accessibilityLabel("Trim end")
                }
                if removeBatchAudio {
                    Label("Audio is muted for every video", systemImage: "speaker.slash")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Toggle(isSingle ? "Remove Audio" : "Remove Audio for This Video", isOn: $edits.removeAudio)
                }
                if !faceOvals.isEmpty {
                    Button("Track Face Ovals Through Clip", systemImage: "person.crop.rectangle") {
                        startTracking(faceOvals, action: .faceOvals)
                    }
                    .disabled(tracking || detectionAction != nil)
                    .accessibilityIdentifier("share.trackFaceOvals")
                }
                if let index = edits.redactions.firstIndex(where: { $0.id == selectedCover }) {
                    Button("Track Selected Area Through Clip", systemImage: "viewfinder") { trackSelectedCover() }
                        .disabled(tracking || detectionAction != nil)
                    Button("Add Manual Keyframe at Preview") {
                        var cover = edits.redactions[index]
                        if cover.keyframes.isEmpty {
                            cover.keyframes = [.init(time: 0, rect: cover.rect, ovalAxes: cover.ovalAxes),
                                               .init(time: asset.duration, rect: cover.rect, ovalAxes: cover.ovalAxes)]
                        }
                        let rect = cover.rect(at: frameTime)
                        cover.setRect(rect, at: frameTime)
                        redactions[index] = cover
                    }.disabled(frameAtPlayhead != nil)
                    if !edits.redactions[index].keyframes.isEmpty {
                        LabeledContent("Moving redaction", value: "\(edits.redactions[index].keyframes.count) keyframes")
                        Button("Make Redaction Static") {
                            if let pose = staticPose(of: edits.redactions[index]) { redactions[index] = pose }
                        }
                        .disabled(staticPose(of: edits.redactions[index]) == nil)
                        Button("Remove Keyframe at Preview") {
                            var cover = edits.redactions[index]
                            let current = staticPose(of: cover)
                            cover.keyframes.removeAll { isPreviewKeyframe($0) }
                            redactions[index] = cover.keyframes.isEmpty ? (current ?? cover) : cover
                        }.disabled(!edits.redactions[index].keyframes.contains(where: isPreviewKeyframe))
                    }
                }
                if let trackingAction {
                    ProgressView(trackingAction.progressTitle)
                    Button("Cancel Tracking", action: cancelTracking)
                }
                if let trackingStatus { Text(trackingStatus).font(.footnote).foregroundStyle(.secondary) }
                if !tracking { faceReviewControls }
                Text("Tracking and interpolation can miss motion. Scrub to adjust the keyframes and review the whole export.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !edits.removeAudio && !removeBatchAudio {
                Section("Silence parts of the audio") {
                    HStack {
                        Button("Start at Playhead") { silenceStart = min(frameTime, asset.duration - 0.1); silenceEnd = max(silenceStart + 0.1, silenceEnd) }
                        Spacer()
                        Button("End at Playhead") { silenceEnd = max(silenceStart + 0.1, frameTime) }
                    }.font(.subheadline).buttonStyle(.borderless)
                    LabeledContent("From", value: timeLabel(silenceStart))
                    Slider(value: $silenceStart, in: 0...max(0.001, asset.duration - 0.1)).accessibilityLabel("Silence start")
                    LabeledContent("Through", value: timeLabel(max(silenceStart + 0.1, min(asset.duration, silenceEnd))))
                    Slider(value: $silenceEnd, in: min(asset.duration, silenceStart + 0.1)...asset.duration).accessibilityLabel("Silence end")
                    Button("Add Silent Section", systemImage: "speaker.slash") {
                        edits.silencedRanges.append(.init(start: silenceStart, end: min(asset.duration, max(silenceStart + 0.1, silenceEnd))))
                    }.disabled(edits.silencedRanges.count >= 100)
                    ForEach(edits.silencedRanges) { range in
                        HStack {
                            Text("\(timeLabel(range.start)) – \(timeLabel(range.end))").font(.caption)
                            Spacer()
                            Button("Remove Silent Section", systemImage: "minus.circle", role: .destructive) { edits.silencedRanges.removeAll { $0.id == range.id } }.labelStyle(.iconOnly)
                        }
                    }
                    Text("Times refer to the original clip. Audio outside these sections is retained.").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        if asset.originalKind != nil {
            Section {
                Text("Shares contain a rendered still. All original components remain in your private gallery.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var detectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            automaticRedactionButton
            suggestedAreasButton
            let style = redactionStyle == .blur ? "blur" : "solid covers"
            Text("Scans on this device and fits \(style) to the areas it detects. Review before sharing.")
                .font(.footnote).foregroundStyle(.secondary)
            if asset.kind == .video {
                Text("Scans the current frame. Use Track Face Ovals Through Clip in Video to follow movement and tilt.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let action = detectionAction {
                HStack {
                    ProgressView(action == .automatic ? "Finding areas to redact…" : "Finding suggested areas…")
                    Spacer()
                    Button("Cancel Scan", action: cancelDetection).buttonStyle(.borderless)
                }
            } else if let suggestionStatus {
                Text(suggestionStatus).font(.footnote).foregroundStyle(.secondary)
            } else if edits.redactions.count >= 100 {
                Text("Remove an existing area to add more. Each item can have up to 100 redactions.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var automaticRedactionButton: some View {
        Button { detect(.automatic) } label: {
            HStack {
                Image(systemName: "wand.and.stars").accessibilityHidden(true)
                Text("Auto Redact").fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(!canStartDetection)
        .accessibilityValue(redactionStyle.title)
        .accessibilityIdentifier("share.autoRedact")
    }

    private var suggestedAreasButton: some View {
        Button { detect(.suggest) } label: {
            HStack {
                Image(systemName: "viewfinder").accessibilityHidden(true)
                Text("Suggest Areas").fixedSize(horizontal: false, vertical: true)
            }
        }
        .buttonStyle(.borderless)
        .disabled(!canStartDetection)
        .accessibilityIdentifier("share.suggestAreas")
    }

    private var outputSettings: some View {
        Section("Output & sharing presets") {
            Menu("Use Sharing Preset", systemImage: "slider.horizontal.3") {
                ForEach(GallerySharingPreset.builtIns + model.sharingPresets) { preset in
                    Button(preset.name) {
                        outputFormat = preset.format.rawValue; maximumDimension = preset.maximumDimension; quality = preset.quality
                        videoMaximumEdge = preset.videoMaximumEdge
                        videoMaximumFrameRate = preset.videoMaximumFrameRate ?? 30
                        if isSingle { edits.removeAudio = preset.removeAudio }
                        else { removeBatchAudio = preset.removeAudio }
                        profile = preset.metadata
                    }
                }
            }
            if request.assets.contains(where: { $0.kind == .photo }) {
                Picker("Photo format", selection: $outputFormat) { ForEach(GalleryOutputFormat.allCases) { Text($0.title).tag($0.rawValue) } }
                Picker("Photo maximum edge", selection: $maximumDimension) { Text("2,048 px").tag(2_048); Text("4,096 px").tag(4_096); Text("8,192 px").tag(8_192) }
                if outputFormat != GalleryOutputFormat.png.rawValue {
                    LabeledContent("Photo quality", value: quality.formatted(.percent.precision(.fractionLength(0))))
                    Slider(value: $quality, in: 0.65...1, step: 0.01).accessibilityLabel("Photo export quality")
                }
            }
            if includesVideo {
                Picker("Video quality", selection: $videoMaximumEdge) { Text("Small · 960 px").tag(960); Text("720p").tag(1_280); Text("1080p").tag(1_920); Text("4K").tag(3_840) }
                Picker("Video frame rate", selection: $videoMaximumFrameRate) { Text("Up to 30 fps").tag(30); Text("Up to 60 fps").tag(60) }
                Text("Higher quality takes more space and processing time. Resolution and frame rate never exceed the source. Video copies use SDR; HDR is not preserved.").font(.footnote).foregroundStyle(.secondary)
                if isSingle, let plan = try? GalleryVideoOutputPlan.make(size: CGSize(width: asset.pixelWidth, height: asset.pixelHeight), sourceFrameRate: Double(videoMaximumFrameRate), edits: sharedEdits) {
                    let estimate = plan.estimatedBytes(duration: max(0, (edits.trimEnd ?? asset.duration) - edits.trimStart))
                    LabeledContent("Estimated size at selected cap", value: ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file)).font(.footnote)
                    Text("Actual size varies. Standard batches are limited to 512 MB; higher-quality batches to 1 GB. Trim or choose a smaller preset when needed.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !isSingle && includesVideo { Toggle("Remove Audio from All Videos", isOn: $removeBatchAudio) }
            Button("Save Current Sharing Preset") { presetName = ""; namesPreset = true }.disabled(model.sharingPresets.count >= 30)
        }
    }

    private func itemNavigation<MenuItems: View>(index: Int, count: Int, change: @escaping (Int) -> Void,
                                                 @ViewBuilder menu: () -> MenuItems) -> some View {
        HStack(spacing: 16) {
            Button("Previous Item", systemImage: "chevron.left") { change(index - 1) }
                .labelStyle(.iconOnly).disabled(index == 0)
                .accessibilityIdentifier("share.previousItem")
            Spacer(minLength: 0)
            Menu(content: menu) {
                Label("\(index + 1) of \(count)", systemImage: "chevron.up.chevron.down")
                    .font(.subheadline.weight(.semibold))
            }
            .accessibilityLabel("Item \(index + 1) of \(count)")
            .accessibilityHint("Opens the item list.")
            Spacer(minLength: 0)
            Button("Next Item", systemImage: "chevron.right") { change(index + 1) }
                .labelStyle(.iconOnly).disabled(index + 1 == count)
                .accessibilityIdentifier("share.nextItem")
        }
        .buttonStyle(.borderless).controlSize(.large)
    }

    private func editsSummary(for edits: GalleryShareEdits) -> String? {
        var details: [String] = []
        if !edits.redactions.isEmpty {
            details.append(edits.redactions.count == 1 ? "1 redaction" : "\(edits.redactions.count) redactions")
        }
        if edits.trimStart > 0 || edits.trimEnd != nil { details.append("Trimmed") }
        if edits.removeAudio { details.append("Audio removed") }
        else if !edits.silencedRanges.isEmpty { details.append("Audio sections muted") }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    @ViewBuilder private var faceReviewControls: some View {
        let targets = faceReview.targets(in: redactions, duration: asset.duration)
        if let first = targets.first {
            if targets.count == 1 {
                Button("Review Face \(first.number)", systemImage: "scope") { reviewFace(first) }
                    .accessibilityHint("Selects the oval and shows its reference frame.")
                    .accessibilityIdentifier("share.reviewUntrackedFace")
            } else {
                Menu("Review Untracked Faces (\(targets.count))", systemImage: "scope") {
                    ForEach(targets) { target in
                        Button("Face \(target.number) · \(timeLabel(target.time))") { reviewFace(target) }
                    }
                }
                .accessibilityIdentifier("share.reviewUntrackedFaces")
            }
        }
    }

    private func reviewFace(_ target: GalleryFaceTrackingReview.Target) {
        selectedCover = target.id
        faceForManualAdjustment = target.id
        inspectedFrame = nil
        revealRedactionCanvas = true
        if frameTime != target.time || previewFrameTime != target.time {
            image = nil
            frameTime = target.time
            frameRevision += 1
        }
    }

    private func scrollToCanvas(using scroll: ScrollViewProxy) {
        guard revealRedactionCanvas, image != nil, previewFrameTime == frameTime else { return }
        scroll.scrollTo("redactionCanvas", anchor: .top)
        revealRedactionCanvas = false
    }

    private func selectItem(_ index: Int) {
        guard request.assets.indices.contains(index), index != selectedItem, !model.isProcessing else { return }
        itemDrafts[asset.id] = ItemDraft(edits: edits, frameTime: frameTime, selectedCover: selectedCover,
                                       trackingStatus: trackingStatus, faceReview: faceReview,
                                       silenceStart: silenceStart, silenceEnd: silenceEnd)
        cancelDetection()
        cancelTracking()
        revealRedactionCanvas = false
        inspectedFrame = nil
        faceForManualAdjustment = nil
        image = nil
        previewError = nil
        selectedItem = index
        let next = request.assets[index]
        let draft = itemDrafts[next.id] ?? ItemDraft(edits: .init(photoEdits: model.organization.items[next.id]?.photoEdits))
        edits = draft.edits
        pastRedactions = []
        futureRedactions = []
        frameTime = draft.frameTime
        selectedCover = draft.selectedCover
        trackingStatus = draft.trackingStatus
        faceReview = draft.faceReview
        silenceStart = draft.silenceStart
        silenceEnd = draft.silenceEnd
        frameRevision += 1
    }

    private func prepare() {
        guard !tracking, detectionAction != .automatic, !model.isProcessing else { return }
        cancelDetection()
        selectedExport = 0
        model.errorMessage = nil
        let configuration = GalleryPreferences.configuration(format: outputFormat, maximumDimension: maximumDimension, quality: quality)
        var editsByID = itemDrafts.mapValues(\.edits)
        editsByID[asset.id] = edits
        let metadata = profile
        let common = sharedEdits
        Task {
            await model.prepareShares(assets: request.assets, configuration: configuration, profile: metadata,
                                      edits: common, itemEdits: editsByID, requestID: request.id)
        }
    }

    @ViewBuilder private func review(_ payload: SharePayload) -> some View {
        if !payload.items.isEmpty {
            let index = min(selectedExport, payload.items.count - 1)
            let item = payload.items[index]
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 20) {
                        Color.clear.frame(height: 0).id("exportTop").accessibilityHidden(true)
                        if payload.items.count > 1 { reviewNavigation(payload, index: index) }
                        GalleryExportPreview(item: item, resumeTime: reviewPosition(for: item), onEditFrame: { time in
                            Task { await returnToEdits(from: payload, item: item, at: time) }
                        }) { state in
                            if state { readyExportID = item.id }
                            else if readyExportID == item.id { readyExportID = nil }
                        }
                        .id(item.id).frame(maxHeight: 460).clipShape(RoundedRectangle(cornerRadius: 20))
                        exportFacts(item)
                        GalleryMetadataComparison(original: item.originalMetadata, exported: item.inspection.fields)
                        reviewActions(payload, item: item)
                        Text("Gallery removes these temporary copies when you close this screen or lock the app.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }.padding(20).frame(maxWidth: 720).frame(maxWidth: .infinity)
                }
                .onChange(of: index) { _, _ in scroll.scrollTo("exportTop") }
            }
        }
    }

    private func reviewNavigation(_ payload: SharePayload, index: Int) -> some View {
        VStack(spacing: 10) {
            itemNavigation(index: index, count: payload.items.count, change: { selectedExport = $0 }) {
                ForEach(payload.items.indices, id: \.self) { position in
                    let item = payload.items[position]
                    let kind = item.kind == .video ? "Video" : "Photo"
                    let status = reviewChecklist.contains(item, in: payload) ? "Reviewed" : "Review pending"
                    Button("\(position + 1). \(kind) · \(status)") { selectedExport = position }
                }
            }
            let reviewed = reviewChecklist.count(in: payload)
            LabeledContent("Copies reviewed", value: "\(reviewed) of \(payload.items.count)").font(.subheadline)
            ProgressView(value: Double(reviewed), total: Double(payload.items.count)).accessibilityHidden(true)
            if reviewed < payload.items.count {
                Text("Check each copy before marking it reviewed. For videos, you can play the clip or inspect individual frames.")
                    .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func exportFacts(_ item: GalleryReviewedExport) -> some View {
        VStack(spacing: 10) {
            LabeledContent("Dimensions", value: "\(item.inspection.width) × \(item.inspection.height)")
            LabeledContent("File", value: "\(item.url.pathExtension.uppercased()) · \(ByteCountFormatter.string(fromByteCount: Int64(item.inspection.byteCount), countStyle: .file))")
            if item.kind == .video {
                LabeledContent("Duration", value: timeLabel(item.inspection.duration))
                LabeledContent("Audio track", value: item.inspection.hasAudio ? "Included" : "None")
                if let rate = item.inspection.frameRate {
                    LabeledContent("Frame rate", value: rate.formatted(.number.precision(.fractionLength(0...2))) + " fps")
                }
            }
        }.font(.subheadline)
    }

    private func reviewActions(_ payload: SharePayload, item: GalleryReviewedExport) -> some View {
        VStack(spacing: 12) {
            if payload.items.count > 1 {
                let reviewed = reviewChecklist.contains(item, in: payload)
                Button {
                    reviewChecklist.setReviewed(!reviewed, item: item, in: payload)
                } label: {
                    Label(reviewed ? "Undo Review" : "Mark This Copy Reviewed",
                          systemImage: reviewed ? "arrow.uturn.backward" : "checkmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).controlSize(.large)
                .disabled(readyExportID != item.id && !reviewed)
                .accessibilityIdentifier("share.markReviewed")
                if reviewed, let next = reviewChecklist.nextUnreviewed(in: payload, after: selectedExport) {
                    Button("Next Unreviewed Copy", systemImage: "arrow.right") { selectedExport = next }
                }
            }
            Button {
                guard model.sharePayload?.id == payload.id, reviewChecklist.canShare(payload) else { return }
                shareToPresent = payload
            } label: {
                Label(payload.items.count == 1 ? "Share This Copy" : "Share \(payload.items.count) Copies", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).accessibilityIdentifier("share.confirm")
            .disabled(!reviewChecklist.canShare(payload) || (payload.items.count == 1 && readyExportID != item.id))
            Button("Back to Edits") { Task { await returnToEdits(from: payload, item: item) } }
        }
    }

    private func returnToEdits(from payload: SharePayload, item: GalleryReviewedExport, at exportTime: CMTime? = nil) async {
        guard model.lock.isUnlocked, !model.isProcessing,
              model.sharePayload?.id == payload.id, model.shareRequest?.id == request.id,
              let sourceIndex = request.assets.firstIndex(where: { $0.id == item.sourceID }) else { return }
        let frame = exportTime.flatMap { item.frameToEdit(at: $0) }
        if exportTime != nil && frame == nil { frameUnavailable = true; return }
        selectItem(sourceIndex)
        inspectedFrame = frame
        if let frame, let exportTime {
            inspectedExportTime = exportTime
            inspectedTiming = videoTiming
            frameTime = frame.sourceTime.seconds
            image = nil
            previewFrameTime = nil
            let faces = faceOvals
            if faces.count == 1 { selectedCover = faces[0].id }
            else if !faces.contains(where: { $0.id == selectedCover }) { selectedCover = nil }
            faceForManualAdjustment = selectedCover
            revealRedactionCanvas = true
        }
        await model.editShareAgain()
    }

    private func reviewPosition(for item: GalleryReviewedExport) -> CMTime? {
        guard let inspectedFrame, item.sourceID == asset.id,
              item.frameToEdit(at: inspectedExportTime)?.sourceTime == inspectedFrame.sourceTime else { return nil }
        return inspectedExportTime
    }

    private func timeLabel(_ seconds: Double) -> String {
        String(format: "%02d:%04.1f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }

    private func isPreviewKeyframe(_ keyframe: GalleryCoverKeyframe) -> Bool {
        frameAtPlayhead != nil ? keyframe.time == frameTime : abs(keyframe.time - frameTime) < 0.02
    }

    private func detect(_ action: DetectionAction) {
        guard canStartDetection, let cgImage = image?.cgImage else { return }
        cancelDetection()
        let id = UUID()
        detectionID = id
        detectionAction = action
        let assetID = asset.id
        let time = frameTime
        let revision = frameRevision
        let options = detectionOptions
        let style = redactionStyle
        let task = Task {
            try await model.suggestSensitiveAreas(in: cgImage, options: options, refineEdges: action == .automatic)
        }
        detectionTask = task
        Task {
            defer {
                if detectionID == id {
                    detectionAction = nil
                    detectionTask = nil
                }
            }
            let outcome = await task.result
            guard detectionID == id, !task.isCancelled, model.lock.isUnlocked,
                  revision == frameRevision, asset.id == assetID, previewFrameTime == time, frameTime == time,
                  detectionOptions == options, model.shareRequest?.id == request.id,
                  action != .automatic || redactionStyle == style else { return }
            switch outcome {
            case let .success(areas):
                let found = areas.filter(\.isValid)
                if found.isEmpty {
                    suggestionStatus = "No areas detected. Add redactions where needed."
                } else if action == .automatic {
                    let result = GalleryAutoRedactionApplication(found, existing: edits.redactions, at: time, style: style)
                    if let last = result.added.last {
                        redactions.append(contentsOf: result.added)
                        selectedCover = last.id
                    }
                    suggestionStatus = automaticRedactionStatus(result)
                } else {
                    suggestions = found
                    suggestionStatus = "Found \(detectedSummary(found)). Review the suggested areas."
                }
            case let .failure(error):
                if !(error is CancellationError) {
                    suggestionStatus = "Detection unavailable. Add redactions where needed."
                }
            }
        }
    }

    private func cancelDetection() {
        detectionID = UUID()
        detectionTask?.cancel()
        detectionTask = nil
        detectionAction = nil
        suggestions = []
        suggestionStatus = nil
    }

    private func detectedSummary(_ areas: [GalleryRedaction]) -> String {
        let labels: [(GalleryDetectionKind, String)] = [
            (.face, "face"), (.text, "text area"), (.code, "code"), (.document, "document")
        ]
        let counts = labels.compactMap { kind, name -> String? in
            let count = areas.count { $0.detectionKind == kind }
            return count == 0 ? nil : "\(count) \(name)\(count == 1 ? "" : "s")"
        }
        return counts.isEmpty ? "\(areas.count) detected areas" : counts.joined(separator: ", ")
    }

    private func automaticRedactionStatus(_ result: GalleryAutoRedactionApplication) -> String {
        var messages = [
            result.added.isEmpty ? "No new areas added."
                : "Added redactions for \(detectedSummary(result.added)). Check their placement."
        ]
        if result.alreadyCovered == 1 { messages.append("1 area was already covered.") }
        if result.alreadyCovered > 1 { messages.append("\(result.alreadyCovered) areas were already covered.") }
        if result.exceedsCapacity == 1 { messages.append("1 more area could not fit within the 100-area limit.") }
        if result.exceedsCapacity > 1 { messages.append("\(result.exceedsCapacity) more areas could not fit within the 100-area limit.") }
        return messages.joined(separator: " ")
    }

    private func trackSelectedCover() {
        guard let cover = edits.redactions.first(where: { $0.id == selectedCover }) else { return }
        startTracking([cover], action: cover.detectionKind == .face && cover.isOval ? .faceOvals : .selectedArea)
    }

    private func restoreRedactions(_ masks: [GalleryRedaction]) {
        if faceReview.discardEdited(in: masks) { trackingStatus = nil }
        edits.redactions = masks
        if let selectedCover, !masks.contains(where: { $0.id == selectedCover }) { self.selectedCover = nil }
    }

    private func undoRedactionChange() {
        guard let previous = pastRedactions.popLast() else { return }
        resetFaceFollow()
        futureRedactions.append(redactions)
        restoreRedactions(previous)
        trackingStatus = nil
    }

    private func redoRedactionChange() {
        guard let next = futureRedactions.popLast() else { return }
        resetFaceFollow()
        pastRedactions.append(redactions)
        restoreRedactions(next)
        trackingStatus = nil
    }

    private func staticPose(of cover: GalleryRedaction) -> GalleryRedaction? {
        var pose = cover
        pose.rect = cover.rect(at: frameTime)
        pose.ovalAxes = cover.ovalAxes(at: frameTime)
        pose.referenceTime = frameTime
        pose.keyframes = []
        return pose.isValid ? pose : nil
    }

    private func startTracking(_ covers: [GalleryRedaction], action: TrackingAction) {
        guard !tracking, detectionAction == nil, !covers.isEmpty else { return }
        let detectedAsset = asset
        let id = UUID()
        trackingID = id
        let start = edits.trimStart, end = edits.trimEnd ?? detectedAsset.duration
        trackingAction = action
        trackingStatus = nil
        trackingWork = Task {
            defer {
                if trackingID == id {
                    trackingAction = nil
                    trackingWork = nil
                }
            }
            do {
                let tracks: [UUID: [GalleryCoverKeyframe]]
                switch action {
                case .faceOvals:
                    tracks = try await model.trackFaceOvals(for: detectedAsset, covers: covers, start: start, end: end)
                case .selectedArea:
                    let cover = covers[0]
                    tracks = [cover.id: try await model.trackCover(for: detectedAsset, cover: cover, start: start, end: end)]
                }
                try Task.checkCancellation()
                guard trackingID == id, model.lock.isUnlocked, model.shareRequest?.id == request.id,
                      asset.id == detectedAsset.id else { return }
                guard edits.trimStart == start, (edits.trimEnd ?? detectedAsset.duration) == end,
                      covers.allSatisfy({ edits.redactions.contains($0) }) else {
                    trackingStatus = "The redactions or clip changed. Track again using the current edits."
                    return
                }
                if !tracks.isEmpty {
                    redactions = redactions.map { cover in
                        guard let frames = tracks[cover.id] else { return cover }
                        var updated = cover
                        updated.keyframes = frames
                        return updated
                    }
                }
                if action == .faceOvals {
                    faceReview.record(covers, tracked: Set(tracks.keys), start: start, end: end)
                }
                if tracks.isEmpty {
                    trackingStatus = "Face tracking needs review. Select an oval to check its placement and add manual keyframes."
                } else if tracks.count < covers.count {
                    trackingStatus = "Tracked \(tracks.count) of \(covers.count) face ovals. Adjust the remaining covers and review the whole clip."
                } else if action == .faceOvals && !faceReview.isEmpty {
                    trackingStatus = "The selected face was tracked. Other face ovals still need review."
                } else {
                    trackingStatus = "Tracking ready. Scrub through the clip to review and adjust the covers."
                }
            } catch {
                if trackingID == id, !Task.isCancelled, !(error is CancellationError) { trackingStatus = error.localizedDescription }
            }
        }
    }

    private func cancelTracking() {
        resetFaceFollow()
        trackingID = UUID()
        trackingWork?.cancel()
        trackingWork = nil
        trackingAction = nil
    }

    private func resetFaceFollow() {
        followTask?.cancel()
        followTask = nil
        followingFrameCount = 0
        appliedFollow = nil
        followMessage = nil
    }

    private func singleFrameCover(_ cover: GalleryRedaction) -> GalleryRedaction {
        guard let appliedFollow, appliedFollow.result.id == cover.id,
              appliedFollow.result.keyframes == cover.keyframes else { return cover }
        var base = cover
        base.keyframes = appliedFollow.base.keyframes
        return base
    }

    private func correctInspectedRect(id: UUID, rect: CGRect, frame: GalleryVideoFrameEdit) -> Bool {
        guard frameAtPlayhead == frame, let index = redactions.firstIndex(where: { $0.id == id }) else { return false }
        var base = singleFrameCover(redactions[index])
        guard base.setRect(rect, for: frame) else { return false }
        appliedFollow = nil
        redactions[index] = base
        changeFollowRange(followingFrameCount)
        return true
    }

    private func changeFollowRange(_ count: Int) {
        followTask?.cancel()
        followTask = nil
        followMessage = nil
        guard let frame = frameAtPlayhead, let index = redactions.firstIndex(where: { $0.id == selectedCover }),
              redactions[index].detectionKind == .face, redactions[index].isOval else { resetFaceFollow(); return }
        let base = singleFrameCover(redactions[index])
        // Always extend the one-frame correction, so shortening a previous run restores its tail.
        appliedFollow = nil
        if redactions[index] != base { redactions[index] = base }
        followingFrameCount = trackingAction == nil && detectionAction == nil ? min(count, frame.followingSourceTimes.count) : 0
        guard followingFrameCount > 0 else { return }
        let times = [frame.sourceTime] + frame.followingSourceTimes.prefix(followingFrameCount)
        let source = asset
        followTask = Task {
            defer { if !Task.isCancelled { followTask = nil } }
            do {
                // Combine repeated nudges of the same oval before decoding the next pictures.
                try await Task.sleep(for: .milliseconds(200))
                let poses = try await model.followCorrectedFace(for: source, cover: base, times: times)
                try Task.checkCancellation()
                guard model.lock.isUnlocked, model.shareRequest?.id == request.id, model.sharePayload == nil,
                      asset.id == source.id, frameAtPlayhead == frame, selectedCover == base.id else { return }
                guard let current = redactions.firstIndex(of: base) else {
                    followingFrameCount = 0
                    followMessage = "The oval changed. Choose a range to follow it again."
                    return
                }
                let followed = max(0, poses.count - 1)
                guard followed > 0 else {
                    followMessage = "Kept this frame only. Gallery couldn’t match the face in the next frame."
                    return
                }
                var result = base
                guard result.applyFollowedFace(poses, for: frame) else {
                    followMessage = "Kept this frame only. The tracked positions couldn’t be added to this oval."
                    return
                }
                redactions[current] = result
                appliedFollow = (base, result)
                if followed == times.count - 1 {
                    followMessage = followed == 1 ? "Followed the face for 1 more frame." : "Followed the face for \(followed) more frames."
                } else {
                    followMessage = "Followed \(followed) of \(times.count - 1) frames. Check the next frame where the match was uncertain."
                }
            } catch {
                if !Task.isCancelled { followMessage = "Kept this frame only. \(error.localizedDescription)" }
            }
        }
    }
}

/// Failed attempts belong to the edited item, trim, and cover geometry that produced them.
struct GalleryFaceTrackingReview {
    struct Target: Identifiable, Equatable {
        let id: UUID
        let number: Int
        let time: Double
    }

    private var untracked: [UUID: GalleryRedaction] = [:]
    private var trim: ClosedRange<Double>?
    var isEmpty: Bool { untracked.isEmpty }

    mutating func record(_ attempted: [GalleryRedaction], tracked: Set<UUID>, start: Double, end: Double) {
        _ = clearIfTrimChanged(start: start, end: end)
        for cover in attempted where cover.detectionKind == .face && cover.isOval {
            untracked[cover.id] = tracked.contains(cover.id) ? nil : cover
        }
        trim = start...end
    }

    mutating func clearIfTrimChanged(start: Double, end: Double) -> Bool {
        guard let trim, trim.lowerBound != start || trim.upperBound != end else { return false }
        self = Self()
        return true
    }

    mutating func discardEdited(in covers: [GalleryRedaction]) -> Bool {
        let previous = untracked.count
        untracked = untracked.filter { covers.contains($0.value) }
        return previous != untracked.count
    }

    func targets(in covers: [GalleryRedaction], duration: Double) -> [Target] {
        let faces = covers.filter { $0.detectionKind == .face && $0.isOval }
        return faces.enumerated().compactMap { index, cover in
            guard untracked[cover.id] == cover else { return nil }
            let reference = min(max(0, duration - 0.001), max(0, cover.referenceTime))
            return Target(id: cover.id, number: index + 1, time: reference)
        }
    }
}

struct GalleryAutoRedactionApplication {
    private(set) var added: [GalleryRedaction] = []
    private(set) var alreadyCovered = 0
    private(set) var exceedsCapacity = 0

    init(_ detected: [GalleryRedaction], existing: [GalleryRedaction], at time: Double, style: GalleryRedactionStyle) {
        guard time.isFinite, (0...600).contains(time) else { return }
        let available = max(0, 100 - existing.count)
        var covers = existing.filter { $0.isValid && (style == .blur || $0.style == .solid) }.map { mask in
            var current = mask
            current.rect = mask.rect(at: time)
            current.ovalAxes = mask.ovalAxes(at: time)
            current.keyframes = []
            return current
        }
        var rectangularCovers = covers.filter { !$0.hasShape }.map(\.rect)
        for detection in detected where detection.isValid {
            if covers.contains(where: { $0.covers(detection) }) || Self.isCovered(detection.rect, by: rectangularCovers) {
                alreadyCovered += 1
            } else if added.count == available {
                exceedsCapacity += 1
            } else {
                var redaction = detection
                redaction.referenceTime = time
                redaction.keyframes = []
                redaction.style = style
                added.append(redaction)
                covers.append(redaction)
                if !redaction.hasShape { rectangularCovers.append(redaction.rect) }
            }
        }
    }

    private static func isCovered(_ target: CGRect, by covers: [CGRect]) -> Bool {
        let overlaps = covers.map { $0.intersection(target) }.filter { !$0.isEmpty }
        if overlaps.contains(target) { return true }
        guard !overlaps.isEmpty else { return false }
        // Every vertical strip has a constant set of intersecting masks.
        let columns = Set([target.minX, target.maxX] + overlaps.flatMap { [$0.minX, $0.maxX] }).sorted()
        let topToBottom = overlaps.sorted { $0.minY < $1.minY }
        return zip(columns, columns.dropFirst()).allSatisfy { left, right in
            var reached = target.minY
            for overlap in topToBottom where overlap.minX <= left && overlap.maxX >= right {
                guard overlap.minY <= reached else { break }
                reached = max(reached, overlap.maxY)
                if reached == target.maxY { return true }
            }
            return false
        }
    }
}

struct GalleryShareReviewChecklist {
    private var payloadID: UUID?
    private var reviewedIDs: Set<UUID> = []

    func contains(_ item: GalleryReviewedExport, in payload: SharePayload) -> Bool {
        payloadID == payload.id && reviewedIDs.contains(item.id)
    }

    func count(in payload: SharePayload) -> Int {
        payload.items.count(where: { contains($0, in: payload) })
    }

    func canShare(_ payload: SharePayload) -> Bool {
        !payload.items.isEmpty && (payload.items.count == 1 || count(in: payload) == payload.items.count)
    }

    mutating func setReviewed(_ reviewed: Bool, item: GalleryReviewedExport, in payload: SharePayload) {
        guard payload.items.contains(where: { $0.id == item.id }) else { return }
        if payloadID != payload.id {
            payloadID = payload.id
            reviewedIDs = []
        }
        if reviewed { reviewedIDs.insert(item.id) }
        else { reviewedIDs.remove(item.id) }
    }

    func nextUnreviewed(in payload: SharePayload, after index: Int) -> Int? {
        let candidates = payload.items.indices.filter { !contains(payload.items[$0], in: payload) }
        return candidates.first { $0 > index } ?? candidates.first
    }
}

private struct GalleryExportPreview: View {
    let item: GalleryReviewedExport
    let resumeTime: CMTime?
    var onEditFrame: (CMTime) -> Void
    var onReady: (Bool) -> Void
    @State private var player: AVPlayer?
    @State private var photo: UIImage?
    @State private var previewFailed = false
    @State private var inspecting = false
    @State private var inspectionStart = CMTime.zero
    @State private var inspectedVideoTime: CMTime?
    @State private var frameRequestedForEditing: CMTime?
    var body: some View {
        ZStack {
            if let player {
                VStack(spacing: 8) {
                    VideoPlayer(player: player)
                        .aspectRatio(CGFloat(item.inspection.width) / CGFloat(max(1, item.inspection.height)), contentMode: .fit)
                    Button("Inspect Video", systemImage: "film") {
                        player.pause()
                        inspectionStart = player.currentTime()
                        inspectedVideoTime = inspectionStart
                        inspecting = true
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("Step through the exported video one frame at a time.")
                    .accessibilityIdentifier("share.inspectVideo")
                }
            }
            else if let photo {
                Button { inspecting = true } label: {
                    Image(uiImage: photo).resizable().scaledToFit()
                        .overlay(alignment: .bottomTrailing) {
                            Label("Inspect Photo", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .foregroundStyle(.white).background(.black.opacity(0.78), in: Capsule())
                                .padding(8)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Inspect exported photo")
                .accessibilityHint("Opens the encoded photo for zooming and panning.")
                .accessibilityIdentifier("share.inspectPhoto")
            }
            else if previewFailed {
                ContentUnavailableView("Preview Unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text("Return to edits and prepare this copy again."))
            } else { ProgressView("Loading exported copy…").frame(minHeight: 120) }
        }
        .task {
            if item.kind == .video {
                let asset = try? GalleryLocalMovie.asset(at: item.url)
                let playable = (try? await asset?.load(.isPlayable)) == true
                guard !Task.isCancelled else { return }
                if let asset, playable {
                    let newPlayer = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                    restoreVideoPosition(on: newPlayer)
                    player = newPlayer
                }
            } else if let thumbnail = await item.photoForReview(maximumEdge: 2_048) {
                guard !Task.isCancelled else { return }
                photo = UIImage(cgImage: thumbnail)
            }
            guard !Task.isCancelled else { return }
            let isReady = player != nil || photo != nil
            previewFailed = !isReady
            onReady(isReady)
        }
        .onDisappear {
            onReady(false)
            player?.pause(); player?.replaceCurrentItem(with: nil); player = nil; photo = nil
        }
        .fullScreenCover(isPresented: $inspecting, onDismiss: {
            if let frame = frameRequestedForEditing {
                frameRequestedForEditing = nil
                onEditFrame(frame)
            } else { restoreVideoPosition(on: player) }
        }) {
            if item.kind == .video {
                GalleryExportVideoInspector(item: item, startingAt: inspectionStart, onEditFrame: { time in
                    frameRequestedForEditing = time
                    inspecting = false
                }, onFrameInspected: { inspectedVideoTime = $0 })
            } else {
                GalleryExportPhotoInspector(item: item)
            }
        }
    }

    private func restoreVideoPosition(on player: AVPlayer?) {
        guard let time = inspectedVideoTime ?? resumeTime, time.isNumeric else { return }
        player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

private struct GalleryMetadataComparison: View {
    let original: [GalleryMetadataField]
    let exported: [GalleryMetadataField]
    private var removed: [GalleryMetadataField] { original.filter { field in !exported.contains { $0.name == field.name } } }
    private var includesLocation: Bool {
        let photoPrefix = (kCGImagePropertyGPSDictionary as String) + "."
        return exported.contains {
            $0.name.hasPrefix(photoPrefix) || $0.name == AVMetadataIdentifier.quickTimeMetadataLocationISO6709.rawValue
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Location tags", value: includesLocation ? "Present" : "None found").font(.subheadline)
            DisclosureGroup("Metadata in this copy (\(exported.count))") {
                if exported.isEmpty { Text("No descriptive metadata.").foregroundStyle(.secondary) }
                ForEach(exported) { field in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(field.name).font(.caption).foregroundStyle(.secondary)
                        Text(field.value).font(.footnote)
                        if let previous = original.first(where: { $0.name == field.name }), previous.value != field.value {
                            Text("Was: \(previous.value)").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 3)
                }
            }
            DisclosureGroup("Removed fields (\(removed.count))") {
                ForEach(removed) { field in
                    Text(field.name).font(.footnote).frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
                }
            }
            Text("Inspected from the output file. Format, dimensions and encoding fields are needed for playback.")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(16).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }
}
