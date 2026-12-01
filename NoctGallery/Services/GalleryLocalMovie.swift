import AVFoundation

/// Local imports, vault resources and rendered copies must play solely from
/// the file Gallery owns. PhotoKit manages the retrieval of Photos assets.
enum GalleryLocalMovie {
    enum PreservationError: LocalizedError {
        case incompleteMovie

        var errorDescription: String? {
            "Gallery can only preserve a movie when all of its media is in the same file."
        }
    }

    static func asset(at url: URL, preciseTiming: Bool = false) throws -> AVURLAsset {
        guard url.isFileURL else { throw VideoSanitizer.VideoError.unsupported }
        return AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetPreferPreciseDurationAndTimingKey: preciseTiming
        ])
    }

    static func requireSelfContainedMedia(in asset: AVURLAsset) async throws {
        let tracks = try await asset.load(.tracks)
        guard !tracks.isEmpty else { throw PreservationError.incompleteMovie }
        for track in tracks {
            try Task.checkCancellation()
            guard try await track.load(.isSelfContained) else { throw PreservationError.incompleteMovie }
        }
    }
}
