@preconcurrency import AVFoundation
import Foundation
import CoreVideo
import UIKit
import VideoToolbox

struct SanitizedVideo: Sendable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: Double
    let frameTimeline: GalleryVideoFrameTimeline
}

struct GalleryVideoFrameEdit: Equatable, Sendable {
    static let maximumFollowingFrames = 12
    let sourceTime: CMTime
    let previousSourceTime: CMTime?
    private let upcomingTimes: [CMTime]
    private let trimEnd: CMTime?

    var nextSourceTime: CMTime? { upcomingTimes.first }
    var followingSourceTimes: [CMTime] { Array(upcomingTimes.prefix(Self.maximumFollowingFrames)) }

    init(sourceTime: CMTime, previousSourceTime: CMTime?, nextSourceTime: CMTime?) {
        self.init(sourceTime: sourceTime, previousSourceTime: previousSourceTime,
                  upcomingTimes: nextSourceTime.map { [$0] } ?? [], trimEnd: nil)
    }

    fileprivate init(sourceTime: CMTime, previousSourceTime: CMTime?, upcomingTimes: [CMTime], trimEnd: CMTime?) {
        self.sourceTime = sourceTime
        self.previousSourceTime = previousSourceTime
        self.upcomingTimes = upcomingTimes
        self.trimEnd = trimEnd
    }

    /// Hold the original track again at the next output sample, or at the end
    /// of the trim if the correction reached the last picture.
    func restorationTime(afterFollowing count: Int) -> CMTime? {
        upcomingTimes.indices.contains(count) ? upcomingTimes[count] : trimEnd
    }
}

/// The redaction renderer uses the composition's source clock. The writer
/// exposes those same pictures on a movie timeline beginning at the trim.
struct GalleryVideoFrameTimeline: Sendable {
    let range: CMTimeRange
    let sourceTimes: [CMTime]

    func frameToEdit(at exportTime: CMTime) -> GalleryVideoFrameEdit? {
        guard exportTime.isNumeric, exportTime >= .zero, exportTime < range.duration, !sourceTimes.isEmpty else { return nil }
        let requested = CMTimeAdd(exportTime, range.start)
        var low = 0
        var high = sourceTimes.count
        while low < high {
            let mid = low + (high - low) / 2
            if sourceTimes[mid] < requested { low = mid + 1 } else { high = mid }
        }
        // Core Media clips a picture that straddles the trim to time zero.
        let index = exportTime == .zero && sourceTimes[0] <= range.start ? 0 : low
        guard sourceTimes.indices.contains(index),
              max(.zero, CMTimeSubtract(sourceTimes[index], range.start)) == exportTime else { return nil }
        let next = index + 1
        let end = min(sourceTimes.count, next + GalleryVideoFrameEdit.maximumFollowingFrames + 1)
        return GalleryVideoFrameEdit(sourceTime: sourceTimes[index],
            previousSourceTime: index > 0 ? sourceTimes[index - 1] : nil,
            upcomingTimes: Array(sourceTimes[next..<end]), trimEnd: CMTimeRangeGetEnd(range))
    }
}

/// A fresh video/audio-only composition feeds decoded frames and PCM into new
/// H.264/AAC encoders. No source metadata or ancillary tracks are remuxed.
enum VideoSanitizer {
    enum VideoError: LocalizedError {
        case unsupported, tooLarge, conversionFailed, metadataVerification
        var errorDescription: String? {
            switch self {
            case .unsupported: "This video cannot be processed. Choose a standard video up to 4K and 10 minutes."
            case .tooLarge: "The video exceeds the 1 GB processing limit."
            case .conversionFailed: "The video could not be converted. No share copy was created."
            case .metadataVerification: "The exported video failed its metadata privacy check."
            }
        }
    }

    static func sanitize(asset: AVAsset, to url: URL, profile: SyntheticMetadataProfile?,
                         includeAudio: Bool = true, edits: GalleryShareEdits = .init()) async throws -> SanitizedVideo {
        try Task.checkCancellation()
        if let profile { _ = try profile.validated() }
        if let fileAsset = asset as? AVURLAsset, fileAsset.url.isFileURL {
            let size = try fileAsset.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PrivateMediaStore.maximumBytes else { throw VideoError.tooLarge }
        }
        let duration = try await asset.load(.duration)
        guard duration.seconds.isFinite, duration.seconds > 0, duration.seconds <= 600 else { throw VideoError.unsupported }
        _ = try edits.validated(duration: duration.seconds)
        let start = CMTime(seconds: edits.trimStart, preferredTimescale: 60_000)
        let end = CMTime(seconds: min(duration.seconds, edits.trimEnd ?? duration.seconds), preferredTimescale: 60_000)
        let selectedRange = CMTimeRange(start: start, end: end)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first else { throw VideoError.unsupported }
        let naturalSize = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let frameRate = try await track.load(.nominalFrameRate)
        guard naturalSize.width.isFinite, naturalSize.height.isFinite,
              naturalSize.width > 0, naturalSize.height > 0,
              naturalSize.width * naturalSize.height <= 9_000_000, frameRate.isFinite,
              [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite)
        else { throw VideoError.unsupported }
        let rect = CGRect(origin: .zero, size: naturalSize).applying(transform)
        guard rect.width.isFinite, rect.height.isFinite, rect.minX.isFinite, rect.minY.isFinite,
              rect.width >= 1, rect.height >= 1, max(rect.width, rect.height) <= 16_384 else { throw VideoError.unsupported }
        let plan = try GalleryVideoOutputPlan.make(size: rect.size, sourceFrameRate: Double(frameRate), edits: edits)
        let width = plan.width, height = plan.height
        // CMTime(seconds:) truncates. A nominal Float rate can otherwise put
        // each request just before the source frame and repeat/drop frames.
        let frameDuration = CMTime(value: Int64((600_000 / plan.frameRate).rounded(.up)), timescale: 600_000)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = selectedRange
        let videoOutput = compositionOutput(track: track, duration: duration, transform: transform, rect: rect,
            size: CGSize(width: width, height: height), frameDuration: frameDuration)
        guard reader.canAdd(videoOutput) else { throw VideoError.unsupported }
        reader.add(videoOutput)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieTimeScale = 600_000
        writer.metadata = metadata(profile)
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2],
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: plan.bitRate,
                AVVideoExpectedSourceFrameRateKey: plan.frameRate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel]
        ])
        videoInput.expectsMediaDataInRealTime = false
        videoInput.mediaTimeScale = 600_000
        guard writer.canAdd(videoInput) else { throw VideoError.unsupported }
        writer.add(videoInput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if includeAudio && !edits.removeAudio, let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: false,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2
            ])
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVEncoderBitRateKey: 128_000,
                AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2
            ])
            guard reader.canAdd(output), writer.canAdd(input) else { throw VideoError.unsupported }
            reader.add(output)
            writer.add(input)
            audioOutput = output
            audioInput = input
        }

        do {
            guard writer.startWriting(), reader.startReading() else { throw VideoError.conversionFailed }
            writer.startSession(atSourceTime: start)
            var videoFinished = false
            var audioFinished = audioInput == nil
            var frameCount = 0
            var sourceTimes: [CMTime] = []
            while !videoFinished || !audioFinished {
                try Task.checkCancellation()
                guard writer.status == .writing, reader.status != .failed else { throw VideoError.conversionFailed }
                var advanced = false
                if !videoFinished, videoInput.isReadyForMoreMediaData {
                    if let sample = videoOutput.copyNextSampleBuffer() {
                        guard let buffer = CMSampleBufferGetImageBuffer(sample) else { throw VideoError.conversionFailed }
                        let sourceTime = CMSampleBufferGetPresentationTimeStamp(sample)
                        try edits.redactValidatedFrame(buffer, at: sourceTime.seconds)
                        CVBufferRemoveAllAttachments(buffer)
                        // Supply an explicit duration: appending only a pixel
                        // buffer lets the writer guess the final frame length.
                        var format: CMVideoFormatDescription?
                        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
                            imageBuffer: buffer, formatDescriptionOut: &format) == noErr, let format else { throw VideoError.conversionFailed }
                        var timing = CMSampleTimingInfo(duration: frameDuration,
                            presentationTimeStamp: sourceTime, decodeTimeStamp: .invalid)
                        var frame: CMSampleBuffer?
                        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer,
                            formatDescription: format, sampleTiming: &timing, sampleBufferOut: &frame) == noErr,
                            let frame else { throw VideoError.conversionFailed }
                        CMRemoveAllAttachments(frame)
                        guard videoInput.append(frame) else { throw VideoError.conversionFailed }
                        if sourceTime < end && CMTimeAdd(sourceTime, frameDuration) > start {
                            sourceTimes.append(sourceTime)
                        }
                        frameCount += 1
                        if frameCount.isMultiple(of: 60),
                           (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > PrivateMediaStore.maximumBytes { throw VideoError.tooLarge }
                    } else { videoFinished = true; videoInput.markAsFinished() }
                    advanced = true
                }
                if !audioFinished, let audioInput, let audioOutput, audioInput.isReadyForMoreMediaData {
                    if let sample = audioOutput.copyNextSampleBuffer() {
                        let muted = try GalleryAudioRedaction.mute(sample, ranges: edits.silencedRanges)
                        CMRemoveAllAttachments(muted)
                        guard audioInput.append(muted) else { throw VideoError.conversionFailed }
                    } else { audioFinished = true; audioInput.markAsFinished() }
                    advanced = true
                }
                if !advanced { try await Task.sleep(for: .milliseconds(2)) }
            }
            guard frameCount > 0, reader.status == .completed else { throw VideoError.conversionFailed }
            writer.endSession(atSourceTime: end)
            await writer.finishWriting()
            try Task.checkCancellation()
            guard writer.status == .completed else { throw VideoError.conversionFailed }
            guard (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= PrivateMediaStore.maximumBytes else { throw VideoError.tooLarge }
            try QuickTimeTimestamps.rewrite(url, date: profile?.capturedAt)
            try MediaFileProtection.protect(url)
            try await verify(url: url, profile: profile)
            return SanitizedVideo(url: url, pixelWidth: width, pixelHeight: height, duration: selectedRange.duration.seconds,
                frameTimeline: GalleryVideoFrameTimeline(range: selectedRange, sourceTimes: sourceTimes))
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func compositionOutput(track: AVAssetTrack, duration: CMTime, transform: CGAffineTransform,
                                          rect: CGRect, size: CGSize, frameDuration: CMTime) -> AVAssetReaderVideoCompositionOutput {
        let composition = AVMutableVideoComposition()
        composition.renderSize = size
        composition.frameDuration = frameDuration
        composition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        composition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        composition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        let scale = min(size.width / rect.width, size.height / rect.height)
        let normalized = transform.concatenating(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
        layer.setTransform(normalized, at: .zero)
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        let output = AVAssetReaderVideoCompositionOutput(videoTracks: [track],
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        return output
    }

    /// Read the source composition precisely at the time its blur was rendered. A raw
    /// track seek can fail inside a leading edit-list gap that the compositor renders black.
    @concurrent
    static func sourceFrame(for asset: AVAsset, at time: CMTime, maximumDimension: Int) async throws -> CGImage {
        try Task.checkCancellation()
        let duration = try await asset.load(.duration)
        guard time.isNumeric, time >= .zero, time < duration, maximumDimension > 0,
              let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoError.unsupported }
        let transform = try await track.load(.preferredTransform)
        let rect = try await CGRect(origin: .zero, size: track.load(.naturalSize)).applying(transform)
        guard rect.width.isFinite, rect.height.isFinite, rect.width >= 1, rect.height >= 1,
              max(rect.width, rect.height) <= 16_384 else { throw VideoError.unsupported }
        let scale = min(1, CGFloat(min(maximumDimension, 4_096)) / max(rect.width, rect.height))
        let size = CGSize(width: max(2, Int(rect.width * scale) / 2 * 2), height: max(2, Int(rect.height * scale) / 2 * 2))
        let tick = CMTime(value: 1, timescale: 600_000)
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: time, duration: min(tick, CMTimeSubtract(duration, time)))
        let output = compositionOutput(track: track, duration: duration, transform: transform, rect: rect,
            size: size, frameDuration: CMTime(value: 1, timescale: 60))
        guard reader.canAdd(output) else { throw VideoError.unsupported }
        reader.add(output)
        try Task.checkCancellation()
        guard reader.startReading() else { throw reader.error ?? VideoError.conversionFailed }
        defer { if reader.status == .reading { reader.cancelReading() } }
        guard let sample = output.copyNextSampleBuffer(), sample.presentationTimeStamp == time,
              let buffer = sample.imageBuffer else { throw reader.error ?? VideoError.conversionFailed }
        try Task.checkCancellation()
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr,
              let image else { throw VideoError.conversionFailed }
        return image
    }

    static func metadata(_ profile: SyntheticMetadataProfile?) -> [AVMetadataItem] {
        guard let profile else { return [] }
        var pairs: [(AVMetadataIdentifier, String)] = [
            (.quickTimeMetadataCreationDate, ISO8601DateFormatter().string(from: profile.capturedAt))
        ]
        if profile.includesEquipment {
            pairs.append((.quickTimeMetadataMake, profile.make)); pairs.append((.quickTimeMetadataModel, profile.model))
        }
        if let location = profile.location { pairs.append((.quickTimeMetadataLocationISO6709, MetadataForge.iso6709(location))) }
        return pairs.map { identifier, value in
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            item.dataType = kCMMetadataBaseDataType_UTF8 as String
            return item
        }
    }

    static func verify(url: URL, profile: SyntheticMetadataProfile?) async throws {
        try QuickTimeTimestamps.verify(url, date: profile?.capturedAt)
        let asset = try GalleryLocalMovie.asset(at: url)
        let expected = Dictionary(uniqueKeysWithValues: metadata(profile).compactMap { item -> (String, String)? in
            guard let id = item.identifier?.rawValue, let value = item.stringValue else { return nil }
            return (id, value)
        })
        var actual: [String: String] = [:]
        for format in try await asset.load(.availableMetadataFormats) {
            for item in try await asset.loadMetadata(for: format) {
                guard let id = item.identifier?.rawValue,
                      let value = try await item.load(.stringValue), expected[id] == value else { throw VideoError.metadataVerification }
                actual[id] = value
            }
        }
        guard actual == expected else { throw VideoError.metadataVerification }
        for track in try await asset.load(.tracks) {
            guard [.video, .audio].contains(track.mediaType),
                  try await track.load(.metadata).isEmpty else { throw VideoError.metadataVerification }
        }
    }

    static func thumbnail(url: URL) async throws -> Data {
        let generator = AVAssetImageGenerator(asset: try GalleryLocalMovie.asset(at: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 600)
        let result = try await generator.image(at: .zero)
        guard let data = UIImage(cgImage: result.image).jpegData(compressionQuality: 0.8) else { throw VideoError.conversionFailed }
        return data
    }
}
