import Foundation

struct GallerySmartAlbum: Codable, Equatable, Identifiable, Sendable {
    static let maximumCount = 50

    let id: UUID
    var name: String
    var rules: GallerySmartAlbumRules

    init(id: UUID = UUID(), name: String, rules: GallerySmartAlbumRules) {
        self.id = id
        self.name = name
        self.rules = rules
    }

    func validated() throws -> Self {
        guard GalleryOrganization.validName(name), rules.isValid else {
            throw PrivateMediaStore.StoreError.invalidRecord
        }
        return self
    }
}

enum GallerySmartAlbumChange: Sendable {
    case save(GallerySmartAlbum, replacing: Bool)
    case delete(UUID)
}

struct GallerySmartAlbumRules: Codable, Equatable, Sendable {
    var query = ""
    var kind: GalleryMediaKind?
    var format = GalleryFormatFilter.all
    var tag = ""
    var favoritesOnly = false
    var albumID: UUID?
    var captureDates: DateInterval?
    var minimumDuration = 0.0
    var sort = GallerySort.relevance

    var hasCriteria: Bool {
        !query.isEmpty || kind != nil || format != .all || !tag.isEmpty || favoritesOnly ||
            albumID != nil || captureDates != nil || minimumDuration > 0
    }

    var isValid: Bool {
        hasCriteria &&
            (query.isEmpty || GalleryOrganization.validName(query, maximum: 512)) &&
            (tag.isEmpty || GalleryOrganization.validName(tag, maximum: 40)) &&
            [0.0, 30.0, 60.0, 300.0].contains(minimumDuration) &&
            captureDates.map { $0.start > .distantPast && $0.end < .distantFuture && $0.duration > 0 } != false
    }

    struct Match {
        let scope: GallerySearchScope
        let hits: [String: GallerySearchHit]

        func includes(_ asset: PhotoAssetRecord, organization: GalleryOrganization) -> Bool {
            scope.includes(asset, organization: organization) && (scope.subject.isEmpty || hits[asset.id] != nil)
        }
    }

    func match(in searchIndex: GallerySearchIndex, now: Date, calendar: Calendar = .current) -> Match {
        let scope = GallerySearchScope.parse(query, now: now, calendar: calendar)
        let hits = scope.subject.isEmpty ? [:] : searchIndex.search(scope.subject)
        return Match(scope: scope, hits: hits)
    }

    func includes(_ asset: PhotoAssetRecord, organization: GalleryOrganization, match: Match) -> Bool {
        let item = organization.items[asset.id]
        guard asset.source == .privateLibrary, item?.deletedAt == nil,
              includesMedia(asset), !favoritesOnly || item?.favorite == true,
              albumID.map({ item?.albumIDs.contains($0) == true }) != false,
              tag.isEmpty || item?.tags.contains(tag) == true else { return false }
        return match.includes(asset, organization: organization)
    }

    func includesMedia(_ asset: PhotoAssetRecord) -> Bool {
        if let kind, asset.kind != kind { return false }
        if let captureDates {
            guard let date = asset.creationDate, date >= captureDates.start, date < captureDates.end else { return false }
        }
        return format.matches(asset) &&
            (minimumDuration == 0 || (asset.kind == .video && asset.duration >= minimumDuration))
    }

    static func dateWindow(from first: Date, through last: Date, calendar: Calendar = .current) -> DateInterval? {
        let start = calendar.startOfDay(for: first)
        let lastDay = calendar.startOfDay(for: last)
        guard start <= lastDay, let end = calendar.date(byAdding: .day, value: 1, to: lastDay) else { return nil }
        return DateInterval(start: start, end: end)
    }
}
