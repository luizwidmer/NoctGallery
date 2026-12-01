@preconcurrency import AVFoundation
import Foundation

struct GalleryExportVideoFrames: Sendable {
    let times: [CMTime]
    private let asset: AVURLAsset

    private enum InspectionError: LocalizedError {
        case unavailable, frameUnavailable

        var errorDescription: String? {
            switch self {
            case .unavailable: "The frames in this exported video could not be read."
            case .frameUnavailable: "This frame could not be decoded from the exported video."
            }
        }
    }

    @concurrent
    static func open(url: URL) async throws -> Self {
        try Task.checkCancellation()
        guard url.isFileURL else { throw InspectionError.unavailable }
        let asset = try GalleryLocalMovie.asset(at: url, preciseTiming: true)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw InspectionError.unavailable }
        let reader = try AVAssetReader(asset: asset)
        // Read sample references without decoding pixels or retaining compressed frame data.
        let output = AVAssetReaderSampleReferenceOutput(track: track)
        guard reader.canAdd(output) else { throw InspectionError.unavailable }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? InspectionError.unavailable }
        defer { if reader.status == .reading { reader.cancelReading() } }

        var times: [CMTime] = []
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard sample.numSamples > 0 else { continue }
            // Gallery writes one H.264 picture per video sample. An edit list can also
            // supply decode-only preroll and shift the remaining pictures onto the movie timeline.
            guard sample.numSamples == 1 else { throw InspectionError.unavailable }
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            if attachments?.first?[kCMSampleAttachmentKey_DoNotDisplay as String] as? Bool == true { continue }
            let time = sample.outputPresentationTimeStamp
            guard time.isNumeric, time >= .zero else { throw InspectionError.unavailable }
            // Exports are limited to ten minutes at 60 fps. Allow for a partial final frame.
            guard times.count < 600 * 60 + 1 else { throw InspectionError.unavailable }
            times.append(time)
        }
        try Task.checkCancellation()
        guard reader.status == .completed, !times.isEmpty else { throw reader.error ?? InspectionError.unavailable }
        times.sort() // Compressed video may be delivered in decode order.
        guard zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { throw InspectionError.unavailable }
        return Self(times: times, asset: asset)
    }

    func index(atOrBefore time: CMTime) -> Int {
        guard time.isNumeric else { return 0 }
        var lower = 0
        var upper = times.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if times[middle] <= time { lower = middle + 1 }
            else { upper = middle }
        }
        return max(0, lower - 1)
    }

    @concurrent
    func image(at index: Int) async throws -> CGImage {
        try Task.checkCancellation()
        guard times.indices.contains(index) else { throw InspectionError.frameUnavailable }
        let time = times[index]
        // Each request has its own generator so cancelling a scrub cannot cancel its successor.
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 4_096, height: 4_096)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await withTaskCancellationHandler {
            let frame = try await generator.image(at: time)
            try Task.checkCancellation()
            guard frame.actualTime == time else { throw InspectionError.frameUnavailable }
            return frame.image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }
}
