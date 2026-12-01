import CoreMedia
import SwiftUI

struct GalleryExportVideoInspector: View {
    let item: GalleryReviewedExport
    var startingAt: CMTime = .zero
    var onEditFrame: ((CMTime) -> Void)? = nil
    var onFrameInspected: (CMTime) -> Void = { _ in }

    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var frames: GalleryExportVideoFrames?
    @State private var openFailed = false
    @State private var openAttempt = 0
    @State private var leavingInspector = false

    private var isCurrent: Bool {
        model.lock.isUnlocked && model.sharePayload?.items.contains(where: { $0.id == item.id }) == true
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if isCurrent {
                    if let frames {
                        VideoFrameReview(frames: frames, startingAt: startingAt, onEditFrame: editAction) { time in
                            if isCurrent && !leavingInspector { onFrameInspected(time) }
                        }
                    } else if openFailed {
                        ContentUnavailableView {
                            Label("Video Unavailable", systemImage: "film")
                        } description: {
                            Text("Gallery couldn’t read the frames in this exported copy.")
                        } actions: {
                            Button("Try Again") { openAttempt += 1 }
                        }
                    } else {
                        ProgressView("Reading video frames…")
                    }
                }
            }
            .navigationTitle("Inspect Video")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard !leavingInspector else { return }
                        leavingInspector = true
                        dismiss()
                    }
                }
            }
            .task(id: openAttempt) {
                guard isCurrent else { return }
                openFailed = false
                do {
                    let source = try await GalleryExportVideoFrames.open(url: item.url)
                    guard !Task.isCancelled, isCurrent else { return }
                    frames = source
                } catch {
                    if !Task.isCancelled, isCurrent { openFailed = true }
                }
            }
        }
        .disabled(leavingInspector)
        .preferredColorScheme(.dark)
        .onChange(of: isCurrent, initial: true) { _, current in
            if !current { frames = nil; dismiss() }
        }
        .onDisappear { frames = nil }
    }

    private var editAction: ((CMTime) -> Void)? {
        guard let onEditFrame else { return nil }
        return { time in
            guard isCurrent, !leavingInspector else { return }
            leavingInspector = true
            onEditFrame(time)
        }
    }
}

private struct VideoFrameReview: View {
    let frames: GalleryExportVideoFrames
    let onEditFrame: ((CMTime) -> Void)?
    let onFrameInspected: (CMTime) -> Void

    @State private var selection: Int
    @State private var displayed: (index: Int, image: UIImage)?
    @State private var failedIndex: Int?
    @State private var frameAttempt = 0
    @State private var zoomed = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(frames: GalleryExportVideoFrames, startingAt: CMTime, onEditFrame: ((CMTime) -> Void)?,
         onFrameInspected: @escaping (CMTime) -> Void) {
        self.frames = frames
        self.onEditFrame = onEditFrame
        self.onFrameInspected = onFrameInspected
        _selection = State(initialValue: frames.index(atOrBefore: startingAt))
    }

    private var lastIndex: Int { frames.times.count - 1 }
    private var displayedIndex: Int { failedIndex == selection ? selection : displayed?.index ?? selection }
    private func timeLabel(for index: Int) -> String { GalleryVideoTimelineView.label(frames.times[index].seconds) }
    private struct FrameRequest: Equatable { let index: Int; let attempt: Int }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let displayed {
                    GalleryZoomImage(image: displayed.image, zoomed: $zoomed,
                                     preservesZoomOnFrameChange: true, imageLabel: "Video frame")
                        .opacity(failedIndex == selection ? 0 : 1)
                        .accessibilityHidden(failedIndex == selection)
                }
                if failedIndex == selection {
                    VStack(spacing: 10) {
                        Text("This frame couldn’t be displayed.")
                        Button("Retry Frame") { frameAttempt += 1 }
                    }
                } else if displayed == nil {
                    ProgressView("Loading frame…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 4) {
                if verticalSizeClass == .compact && !dynamicTypeSize.isAccessibilitySize {
                    HStack(spacing: 16) {
                        readout
                        previous
                        scrubber
                        next
                        editFrameButton
                    }
                } else {
                    HStack {
                        previous
                        Spacer(minLength: 4)
                        readout
                        Spacer(minLength: 4)
                        next
                    }
                    scrubber
                    editFrameButton
                }
            }
            .padding(.horizontal, 20).padding(.vertical, 6)
            .frame(maxWidth: 760)
        }
        .task(id: FrameRequest(index: selection, attempt: frameAttempt)) {
            let requested = selection
            failedIndex = nil
            guard displayed?.index != requested else { return }
            do {
                let frame = try await frames.image(at: requested)
                guard !Task.isCancelled, requested == selection else { return }
                displayed = (requested, UIImage(cgImage: frame))
                onFrameInspected(frames.times[requested])
            } catch {
                if !Task.isCancelled, requested == selection { failedIndex = requested }
            }
        }
        .onDisappear { displayed = nil }
    }

    @ViewBuilder private var editFrameButton: some View {
        if let onEditFrame {
            Button("Edit This Frame", systemImage: "pencil") {
                guard displayed?.index == selection, failedIndex != selection else { return }
                onEditFrame(frames.times[selection])
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(displayed?.index != selection || failedIndex == selection)
            .accessibilityHint("Opens the redaction editor at this frame.")
            .accessibilityIdentifier("share.editThisFrame")
        }
    }

    private var readout: some View {
        VStack(spacing: 2) {
            Text("Frame \(displayedIndex + 1) of \(frames.times.count)").font(.headline)
                .accessibilityIdentifier("share.videoFrameNumber")
            Text(timeLabel(for: displayedIndex)).font(.caption).foregroundStyle(.secondary)
                .overlay(alignment: .trailing) {
                    if displayedIndex != selection {
                        ProgressView().controlSize(.mini).offset(x: 18)
                    }
                }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
    }

    private var previous: some View {
        Button { selection = max(0, selection - 1) } label: {
            Image(systemName: "backward.end.fill").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Previous frame")
        .accessibilityIdentifier("share.previousVideoFrame")
        .disabled(selection == 0)
    }

    private var next: some View {
        Button { selection = min(lastIndex, selection + 1) } label: {
            Image(systemName: "forward.end.fill").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel("Next frame")
        .accessibilityIdentifier("share.nextVideoFrame")
        .disabled(selection == lastIndex)
    }

    @ViewBuilder private var scrubber: some View {
        if lastIndex > 0 {
            Slider(value: Binding(get: { Double(selection) }, set: { selection = Int($0.rounded()) }),
                   in: 0...Double(lastIndex), step: 1)
                .accessibilityLabel("Video frame")
                .accessibilityValue("Frame \(selection + 1) of \(frames.times.count), \(timeLabel(for: selection))")
                .accessibilityIdentifier("share.videoFrameScrubber")
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: selection = min(lastIndex, selection + 1)
                    case .decrement: selection = max(0, selection - 1)
                    @unknown default: break
                    }
                }
        }
    }
}
