@preconcurrency import Photos
import SwiftUI

struct GalleryView: View {
    private enum Collection: Equatable {
        case all, favorites, album(UUID), smartAlbum(UUID)
    }

    private enum SmartAlbumSheet: Identifiable {
        case manage, create(GallerySmartAlbumRules), edit(GallerySmartAlbum)

        var id: String {
            switch self {
            case .manage: "manage"
            case .create: "create"
            case .edit(let album): album.id.uuidString
            }
        }
    }

    @EnvironmentObject private var lock: GalleryLockController
    @EnvironmentObject private var model: GalleryViewModel
    var source: GallerySource = .photos
    @Binding private var entryAction: GalleryPrivateEntryAction?
    @State private var searchText = ""
    @State private var filter = "all"
    @State private var showCamera = false
    @State private var collection = Collection.all
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var showsAlbums = false
    @State private var smartAlbumSheet: SmartAlbumSheet?
    @State private var capturedSmartAlbumRules: GallerySmartAlbumRules?
    @State private var showsOrganize = false
    @State private var pendingDeletion: BatchDeletion?
    @State private var batchBusy = false
    @State private var sort = GallerySort.relevance
    @State private var formatFilter = GalleryFormatFilter.all
    @State private var tagFilter = ""
    @State private var dateFilter = false
    @State private var earliestDate = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var latestDate = Date()
    @State private var minimumDuration = 0.0
    @State private var showsFilters = false
    @State private var showsImport = false
    @State private var showsInbox = false
    @State private var showsDuplicates = false
    @State private var showsSmartSearch = false
    @State private var showsDeleted = false
    @State private var viewingAsset: PhotoAssetRecord?
    @State private var browseDate = Date()
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    private var columnCount: Int { dynamicTypeSize.isAccessibilitySize ? (sizeClass == .regular ? 2 : 1) : model.gridDensity * (sizeClass == .regular ? 2 : 1) }

    init(source: GallerySource = .photos, initialSearchText: String = "",
         entryAction: Binding<GalleryPrivateEntryAction?> = .constant(nil)) {
        self.source = source
        _entryAction = entryAction
        _searchText = State(initialValue: initialSearchText)
        _sort = State(initialValue: source == .photos ? .newest : .relevance)
    }

    private var selectedAssets: [PhotoAssetRecord] {
        (source == .photos ? model.assets : model.privateAssets).filter { selection.contains($0.id) }
    }

    private var searchScope: GallerySearchScope { GallerySearchScope.parse(searchText, now: browseDate) }
    private var hasSearch: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var advancedFilterCount: Int {
        [formatFilter != .all, !tagFilter.isEmpty, dateFilter, minimumDuration > 0].count(where: { $0 })
    }

    private var hasTemporaryFilters: Bool {
        filter != "all" || advancedFilterCount > 0
    }

    private var hasFilters: Bool {
        hasTemporaryFilters || collection != .all
    }

    private var activeSmartAlbum: GallerySmartAlbum? {
        guard case .smartAlbum(let id) = collection else { return nil }
        return model.organization.savedSmartAlbums.first { $0.id == id }
    }

    private var currentRules: GallerySmartAlbumRules {
        var rules = GallerySmartAlbumRules(
            query: searchText.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: GalleryMediaKind(rawValue: filter), format: formatFilter, tag: tagFilter,
            favoritesOnly: collection == .favorites,
            captureDates: dateFilter ? GallerySmartAlbumRules.dateWindow(from: earliestDate, through: latestDate) : nil,
            minimumDuration: minimumDuration, sort: sort
        )
        if case .album(let id) = collection { rules.albumID = id }
        return rules
    }

    private func filteredAssets(scope: GallerySearchScope, hits: [String: GallerySearchHit], savedRules: GallerySmartAlbumRules?,
                                savedMatch: GallerySmartAlbumRules.Match?) -> [PhotoAssetRecord] {
        let assets = source == .photos ? model.assets : model.privateAssets
        let rules = currentRules
        let currentMatch = GallerySmartAlbumRules.Match(scope: scope, hits: hits)
        let result = assets.filter { asset in
            if source == .privateLibrary {
                if let savedRules, let savedMatch,
                   !savedRules.includes(asset, organization: model.organization, match: savedMatch) { return false }
                return rules.includes(asset, organization: model.organization, match: currentMatch)
            }
            return rules.includesMedia(asset) && scope.includes(asset, organization: model.organization) &&
                GalleryVisualSearch.matches(scope.subject, text: asset.dateLabel + " " + asset.dimensionsLabel + " " + asset.mediaTitle, tags: [])
        }
        let sorted = GalleryLibraryQuery.sorted(result, by: sort, sizes: model.storageItems)
        let relevance = scope.subject.isEmpty ? (savedMatch?.hits ?? [:]) : hits
        if source == .privateLibrary, sort == .relevance, !relevance.isEmpty {
            let order = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($0.element.id, $0.offset) })
            return sorted.sorted { a, b in
                let x = relevance[a.id]?.score ?? 0, y = relevance[b.id]?.score ?? 0
                return x == y ? order[a.id, default: 0] < order[b.id, default: 0] : x > y
            }
        }
        return sorted
    }

    var body: some View {
        if sizeClass == .regular, source == .privateLibrary {
            NavigationSplitView { sidebar.navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 300) } detail: { navigationContent }
                .navigationSplitViewStyle(.balanced)
        } else { navigationContent }
    }

    private var navigationContent: some View {
        let scope = searchScope
        let hits = source == .privateLibrary && !scope.subject.isEmpty
            ? model.searchIndex.search(scope.subject, interpretation: model.interpretedSearch.flatMap { $0.query == scope.subject ? $0.plan : nil })
            : [:]
        let smartAlbum = activeSmartAlbum
        let savedMatch = smartAlbum?.rules.match(in: model.searchIndex, now: browseDate)
        let visibleAssets = filteredAssets(scope: scope, hits: hits, savedRules: smartAlbum?.rules, savedMatch: savedMatch)
        let visibleHits = hasSearch ? hits : (savedMatch?.hits ?? [:])
        return NavigationStack {
            VStack(spacing: 0) {
                Picker("Media", selection: $filter) {
                    Text("All").tag("all")
                    Text("Photos").tag("photo")
                    Text("Videos").tag("video")
                }
                .pickerStyle(.segmented).padding(.horizontal, 16).padding(.vertical, 10)
                if source == .privateLibrary {
                    if sizeClass != .regular { ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            collectionButton("All Items", destination: .all, icon: "square.grid.2x2")
                            collectionButton("Favorites", destination: .favorites, icon: "heart")
                            ForEach(model.organization.savedSmartAlbums) {
                                collectionButton($0.name, destination: .smartAlbum($0.id), icon: "line.3.horizontal.decrease.circle")
                            }
                            ForEach(model.organization.albums) { collectionButton($0.name, destination: .album($0.id), icon: "folder") }
                        }.padding(.horizontal, 16).padding(.bottom, 10)
                    }
                    }
                    if !searchText.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            if model.interpretingSearchQuery == searchScope.subject {
                                ProgressView("Interpreting search…").font(.footnote)
                            } else if let interpreted = model.interpretedSearch, interpreted.query == searchScope.subject {
                                Label("AI: \(interpreted.plan.displayTerms)", systemImage: "sparkles").font(.footnote)
                                Text(interpreted.plan.matchScopeDescription).font(.caption)
                            } else if let message = model.searchInterpretationMessage {
                                Text(message).font(.caption)
                            }
                        }.foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                }
                if !searchScope.labels.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack { ForEach(searchScope.labels, id: \.self) { Text($0).font(.caption).padding(8).background(.thinMaterial, in: Capsule()) } }.padding(.horizontal, 16)
                    }.padding(.bottom, 8)
                }
                if model.exportingAssetID == "files" || model.exportingAssetID == "incoming" {
                    HStack { ProgressView(model.processingMessage ?? "Importing…"); Spacer(); Button("Cancel Import") { model.cancelImport() } }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                }
                if !model.isLoading && (hasSearch || hasFilters) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Items shown: \(visibleAssets.count)").font(.footnote.weight(.medium))
                        if hasSearch, source == .privateLibrary, model.organization.visualSearchEnabled == true {
                            let photos = model.privateAssets.filter { $0.kind == .photo }
                            let tagged = photos.filter { model.organization.items[$0.id]?.visualTags != nil }.count
                            Text("Object search covers \(tagged) of \(photos.count) photos.").font(.caption).foregroundStyle(.secondary)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 8)
                }
                if model.isLoading { Spacer(); ProgressView("Reading library…"); Spacer() }
                else if visibleAssets.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        if source == .photos && model.authorizationStatus == .limited {
                            Label("Selected photos and videos", systemImage: "photo.badge.checkmark")
                                .font(.footnote).foregroundStyle(.secondary).padding(.bottom, 8)
                        }
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(mediaSections(for: visibleAssets)) { section in
                                if let title = section.title { Text(title).font(.headline).padding(.top, 8) }
                                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columnCount), spacing: 8) {
                                    ForEach(section.assets) { asset in
                                        VStack(alignment: .leading, spacing: 5) {
                                            Button { if selecting { toggleSelection(asset.id) } else { viewingAsset = asset } } label: { tile(asset) }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel("\(asset.mediaTitle) from \(asset.dateLabel)")
                                                .accessibilityAddTraits(selection.contains(asset.id) ? .isSelected : [])
                                            if let hit = visibleHits[asset.id] {
                                                Text(hit.reason).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                            }
                                        }
                                    }
                                }
                            }
                        }.padding(.horizontal, 16).padding(.bottom, 20)
                    }
                    .refreshable { if source == .photos { model.reload() } }
                }
            }
            .navigationTitle(smartAlbum?.name ?? (source == .photos ? "Photos" : "Private"))
            .searchable(text: $searchText, prompt: source == .privateLibrary ? (model.showsSmartSearch ? "Objects, scenes, tags or text" : "Tags, notes or media details") : "Dates, dimensions or type")
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .fullScreenCover(item: $viewingAsset) { GalleryFullscreenViewer(items: visibleAssets, selectedID: $0.id) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Sort & Filter", systemImage: advancedFilterCount > 0 ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease") {
                        showsFilters = true
                    }
                    .accessibilityValue(advancedFilterCount > 0 ? "\(advancedFilterCount) additional filters" : "No additional filters")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "Done" : "Select") { selecting.toggle(); selection = [] }
                        .disabled(batchBusy)
                }
                if source == .privateLibrary {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Button("Albums", systemImage: "folder") { showsAlbums = true }
                            Button("Smart Albums", systemImage: "line.3.horizontal.decrease.circle") { smartAlbumSheet = .manage }
                            if smartAlbum == nil, currentRules.isValid {
                                Button("Save Current View as Smart Album", systemImage: "folder.badge.plus") {
                                    smartAlbumSheet = .create(currentRules)
                                }
                                .disabled(model.organization.savedSmartAlbums.count >= GallerySmartAlbum.maximumCount)
                            }
                            if let smartAlbum {
                                Button("Edit Smart Album", systemImage: "slider.horizontal.3") { smartAlbumSheet = .edit(smartAlbum) }
                            }
                            if model.showsSmartSearch {
                                Button("Smart Search", systemImage: "sparkle.magnifyingglass") { showsSmartSearch = true }
                                    .disabled(!model.smartFeaturesAvailable)
                            }
                            Button("Import from Files", systemImage: "square.and.arrow.down") { showsImport = true }
                            Button("Incoming Shares (\(model.incomingCount))", systemImage: "tray.and.arrow.down") { showsInbox = true }
                            if model.organization.recentlyDeletedEnabled == true { Button("Recently Deleted", systemImage: "trash") { showsDeleted = true } }
                            Button("Find Duplicates", systemImage: "square.on.square") { showsDuplicates = true }
                        } label: { Label("Library Tools", systemImage: "ellipsis.circle") }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Camera", systemImage: "camera") { showCamera = true }.accessibilityIdentifier("private.camera")
                    }
                    if lock.mode != .off {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Lock", systemImage: "lock") { Task { await model.lockPrivate() } }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    let visibleSelection = Set(visibleAssets.lazy.map(\.id).filter { selection.contains($0) })
                    selectionBar(visibleSelection: visibleSelection)
                }
            }
            .sheet(isPresented: $showsAlbums) { GalleryAlbumsView() }
            .sheet(item: $smartAlbumSheet) { sheet in
                switch sheet {
                case .manage: GallerySmartAlbumsView(openAlbum: openSmartAlbum)
                case .create(let rules): GallerySmartAlbumEditor(album: .init(name: "", rules: rules), isNew: true, didSave: openSmartAlbum)
                case .edit(let album): GallerySmartAlbumEditor(album: album, isNew: false, didSave: openSmartAlbum)
                }
            }
            .sheet(isPresented: $showsSmartSearch) { NavigationStack { GallerySmartSearchView() } }
            .sheet(isPresented: $showsOrganize) { GalleryOrganizeView(ids: selection) }
            .sheet(isPresented: $showsFilters, onDismiss: presentCapturedSmartAlbumRules) { filterSheet }
            .sheet(isPresented: $showsInbox) { NavigationStack { GalleryInboxView() } }
            .sheet(item: Binding(get: { source == .privateLibrary && !showsInbox ? model.importReport : nil }, set: { model.importReport = $0 })) { GalleryImportResultsView(report: $0) }
            .sheet(isPresented: $showsDeleted) { NavigationStack { GalleryRecentlyDeletedView().toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsDeleted = false } } } } }
            .sheet(isPresented: $showsDuplicates) { NavigationStack { GalleryDuplicatesView(ids: selection.isEmpty ? nil : selection) } }
            .fileImporter(isPresented: $showsImport, allowedContentTypes: [.image, .movie], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await model.importFiles(urls) }
                case .failure(let error): model.errorMessage = error.localizedDescription
                }
            }
            .task(id: model.privateAssets.count) { if source == .privateLibrary { await model.refreshStorage() } }
            .task(id: queryRequest) { if source == .privateLibrary { await model.interpretSearchQuery(searchScope.subject) } }
            .onDisappear { if source == .privateLibrary { model.clearSearchInterpretation() } }
            .confirmationDialog(pendingDeletion?.title ?? "Delete private items?",
                                isPresented: Binding(get: { pendingDeletion != nil },
                                                     set: { if !$0 { pendingDeletion = nil } }),
                                titleVisibility: .visible, presenting: pendingDeletion) { deletion in
                Button(model.organization.recentlyDeletedEnabled == true ? "Move to Recently Deleted" : "Delete Permanently", role: .destructive) {
                    batchBusy = true
                    Task {
                        await model.deletePrivateItems(deletion.ids)
                        selection.subtract(deletion.ids)
                        batchBusy = false
                    }
                }
            } message: { _ in
                Text(model.organization.recentlyDeletedEnabled == true
                     ? "You can restore these items for seven days. Photos originals stay in Photos."
                     : "Deletion is permanent in Private Gallery. Photos originals stay in Photos.")
            }
            .onChange(of: model.organization.albums) { _, albums in
                if case .album(let id) = collection, !albums.contains(where: { $0.id == id }) { collection = .all }
            }
            .onChange(of: model.organization.savedSmartAlbums) { previous, albums in
                guard case .smartAlbum(let id) = collection else { return }
                if let album = albums.first(where: { $0.id == id }) {
                    if previous.first(where: { $0.id == id })?.rules.sort != album.rules.sort { sort = album.rules.sort }
                } else {
                    collection = .all
                    sort = .relevance
                }
            }
            .onChange(of: entryAction, initial: true) { _, action in
                guard source == .privateLibrary, let action else { return }
                entryAction = nil
                switch action {
                case .importFiles: showsImport = true
                case .camera: showCamera = true
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase == .active { browseDate = Date() } }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in browseDate = Date() }
            .fullScreenCover(isPresented: $showCamera) { PrivateCameraView() }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let smartAlbum = activeSmartAlbum, !hasSearch, !hasTemporaryFilters {
            ContentUnavailableView {
                Label("No Items in \(smartAlbum.name)", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                if let id = smartAlbum.rules.albumID, !model.organization.albums.contains(where: { $0.id == id }) {
                    Text("The source album was deleted. Edit the rules to choose a different source.")
                } else {
                    Text("Items appear here when they match this Smart Album’s rules.")
                }
            } actions: {
                Button("Edit Smart Album") { smartAlbumSheet = .edit(smartAlbum) }.buttonStyle(.bordered)
                Button("All Items") { selectCollection(.all) }.buttonStyle(.bordered)
            }
        } else if hasSearch || hasFilters {
            ContentUnavailableView {
                Label("No Matching Items", systemImage: "magnifyingglass")
            } description: {
                Text(hasSearch && hasFilters ? "Try a different search or clear your filters."
                     : hasSearch ? "Try a different search." : "Clear the filters to see more items.")
            } actions: {
                if hasSearch {
                    Button("Clear Search") { searchText = "" }.buttonStyle(.bordered)
                }
                if hasFilters {
                    Button("Clear Library Filters") {
                        filter = "all"
                        if activeSmartAlbum == nil { collection = .all }
                        resetAdvancedFilters()
                    }
                    .buttonStyle(.bordered)
                }
                if hasSearch, source == .privateLibrary, model.showsSmartSearch {
                    Button("Smart Search", systemImage: "sparkle.magnifyingglass") { showsSmartSearch = true }
                        .buttonStyle(.bordered).disabled(!model.smartFeaturesAvailable)
                    if !model.smartFeaturesAvailable {
                        Text(model.queryInterpreterAvailability.message).font(.footnote)
                    }
                }
            }
        } else {
            ContentUnavailableView {
                Label(source == .privateLibrary ? "Your Private Gallery" : "No Media Available",
                      systemImage: source == .privateLibrary ? "lock.rectangle.stack" : "photo.stack")
            } description: {
                Text(source == .privateLibrary
                     ? "Take a private photo or video, or copy selected media from the Photos tab."
                     : "Photos and videos you allow access to appear here.")
            } actions: {
                if source == .privateLibrary {
                    Button("Import from Photos", systemImage: "photo.on.rectangle") { model.selectedTab = 0 }.buttonStyle(.borderedProminent)
                    Button("Import from Files", systemImage: "square.and.arrow.down") { showsImport = true }.buttonStyle(.bordered)
                    Button("Open Private Camera", systemImage: "camera") { showCamera = true }.buttonStyle(.bordered)
                }
            }
        }
    }

    private struct MediaSection: Identifiable {
        let id: String
        let title: String?
        var assets: [PhotoAssetRecord]
    }
    private func mediaSections(for assets: [PhotoAssetRecord]) -> [MediaSection] {
        guard model.groupByDate, searchText.isEmpty, sort == .newest || sort == .oldest || sort == .relevance else {
            return [.init(id: "all", title: nil, assets: assets)]
        }
        var result: [MediaSection] = [], positions: [String: Int] = [:]
        for asset in assets {
            let components = asset.creationDate.map { Calendar.current.dateComponents([.year, .month], from: $0) }
            let key = components.map { "\($0.year ?? 0)-\($0.month ?? 0)" } ?? "unknown"
            if let i = positions[key] { result[i].assets.append(asset) }
            else {
                positions[key] = result.count
                result.append(.init(id: key, title: asset.creationDate?.formatted(.dateTime.month(.wide).year().locale(Locale(identifier: "en"))) ?? "Unknown date", assets: [asset]))
            }
        }
        return result
    }
    private var sidebar: some View {
        List {
            Section("Library") {
                sidebarItem("All Items", destination: .all, icon: "square.grid.2x2")
                sidebarItem("Favorites", destination: .favorites, icon: "heart")
            }
            Section("Smart Albums") {
                ForEach(model.organization.savedSmartAlbums) {
                    sidebarItem($0.name, destination: .smartAlbum($0.id), icon: "line.3.horizontal.decrease.circle")
                }
                Button("Manage Smart Albums", systemImage: "line.3.horizontal.decrease.circle") { smartAlbumSheet = .manage }
            }
            Section("Albums") {
                ForEach(model.organization.albums) { sidebarItem($0.name, destination: .album($0.id), icon: "folder") }
                Button("Manage Albums", systemImage: "folder.badge.gearshape") { showsAlbums = true }
            }
            Section("Tools") {
                Button("Import from Files", systemImage: "square.and.arrow.down") { showsImport = true }
                Button("Incoming Shares", systemImage: "tray.and.arrow.down") { showsInbox = true }.badge(model.incomingCount)
                Button("Find Duplicates", systemImage: "square.on.square") { showsDuplicates = true }
                if model.showsSmartSearch {
                    Button("Smart Search", systemImage: "sparkle.magnifyingglass") { showsSmartSearch = true }.disabled(!model.smartFeaturesAvailable)
                }
                if model.organization.recentlyDeletedEnabled == true { Button("Recently Deleted", systemImage: "trash") { showsDeleted = true } }
                Button("View Options", systemImage: "slider.horizontal.3") { showsFilters = true }
            }
        }.navigationTitle("Library")
    }
    private func sidebarItem(_ title: String, destination: Collection, icon: String) -> some View {
        Button { selectCollection(destination) } label: {
            HStack { Label(title, systemImage: icon); Spacer(); if collection == destination { Image(systemName: "checkmark") } }
        }.foregroundStyle(collection == destination ? NoctGalleryTheme.accent : Color.primary)
            .accessibilityAddTraits(collection == destination ? .isSelected : [])
    }

    private struct QueryRequest: Equatable {
        let text: String, generation: UUID, enabled: Bool, available: Bool
        let groups: [GallerySearchAliasGroup]
        let labels: [String]
    }
    private var queryRequest: QueryRequest {
        .init(text: searchScope.subject, generation: model.privateGeneration,
              enabled: model.organization.visualSearchEnabled == true && model.organization.aiQueryInterpretationEnabled == true,
              available: model.queryInterpreterAvailability.isAvailable,
              groups: model.organization.effectiveSearchAliasGroups, labels: model.queryVocabulary)
    }

    private func collectionButton(_ title: String, destination: Collection, icon: String) -> some View {
        Button { selectCollection(destination) } label: {
            Label(title, systemImage: icon).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(collection == destination ? NoctGalleryTheme.accent.opacity(0.18) : Color.secondary.opacity(0.09), in: Capsule())
        }.buttonStyle(.plain).accessibilityAddTraits(collection == destination ? .isSelected : [])
    }

    private func selectCollection(_ destination: Collection) {
        guard destination != collection else { return }
        if case .smartAlbum(let id) = destination,
           let album = model.organization.savedSmartAlbums.first(where: { $0.id == id }) {
            openSmartAlbum(album)
        } else {
            if activeSmartAlbum != nil { sort = .relevance }
            collection = destination
        }
    }

    private func openSmartAlbum(_ album: GallerySmartAlbum) {
        searchText = ""
        filter = "all"
        resetAdvancedFilters()
        sort = album.rules.sort
        collection = .smartAlbum(album.id)
    }

    private func presentCapturedSmartAlbumRules() {
        guard let rules = capturedSmartAlbumRules else { return }
        capturedSmartAlbumRules = nil
        smartAlbumSheet = .create(rules)
    }

    private var filterSheet: some View {
        NavigationStack {
            Form {
                Section("View") {
                    Picker("Thumbnail size", selection: $model.gridDensity) { Text("Large").tag(2); Text("Standard").tag(3); Text("Compact").tag(4) }
                    Toggle("Group by month", isOn: $model.groupByDate)
                    Text("Date groups appear in chronological views. Best matches keeps relevant search results together.").font(.footnote).foregroundStyle(.secondary)
                }
                Section("Sort") {
                    Picker("Order", selection: $sort) {
                        ForEach(GallerySort.allCases.filter { source == .privateLibrary || ($0 != .largest && $0 != .recentlyImported && $0 != .relevance) }) { Text($0.title).tag($0) }
                    }
                }
                if source == .privateLibrary {
                    Section("Format & tags") {
                        Picker("Format", selection: $formatFilter) { ForEach(GalleryFormatFilter.allCases) { Text($0.title).tag($0) } }
                        Picker("Tag", selection: $tagFilter) {
                            Text("Any tag").tag("")
                            ForEach(Array(Set(model.organization.items.values.filter { $0.deletedAt == nil }.flatMap(\.tags))).sorted(), id: \.self) { Text($0).tag($0) }
                        }
                    }
                }
                Section("Capture date") {
                    Toggle("Limit date range", isOn: $dateFilter)
                    if dateFilter {
                        DatePicker("From", selection: $earliestDate, in: ...latestDate, displayedComponents: .date)
                        DatePicker("Through", selection: $latestDate, in: earliestDate..., displayedComponents: .date)
                    }
                }
                Section("Video duration") {
                    Picker("Minimum length", selection: $minimumDuration) {
                        Text("Any length").tag(0.0); Text("30 seconds").tag(30.0); Text("1 minute").tag(60.0); Text("5 minutes").tag(300.0)
                    }
                }
                Section {
                    Button("Reset Sort & Filters") {
                        sort = activeSmartAlbum?.rules.sort ?? (source == .photos ? .newest : .relevance)
                        resetAdvancedFilters()
                    }
                    if source == .privateLibrary, activeSmartAlbum == nil, currentRules.isValid {
                        Button("Save as Smart Album", systemImage: "folder.badge.plus") {
                            capturedSmartAlbumRules = currentRules
                            showsFilters = false
                        }
                        .disabled(model.organization.savedSmartAlbums.count >= GallerySmartAlbum.maximumCount)
                    }
                }
            }
            .navigationTitle("Sort & Filter").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showsFilters = false } } }
        }
    }

    private func resetAdvancedFilters() {
        formatFilter = .all
        tagFilter = ""
        dateFilter = false
        minimumDuration = 0
    }

    private func tile(_ asset: PhotoAssetRecord) -> some View {
        PhotoThumbnailView(asset: asset).aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topLeading) {
                if model.organization.items[asset.id]?.favorite == true {
                    Image(systemName: "heart.fill").foregroundStyle(.white).padding(6)
                        .background(.black.opacity(0.55), in: Circle()).padding(6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if selecting {
                    Image(systemName: selection.contains(asset.id) ? "checkmark.circle.fill" : "circle")
                        .font(.title2).foregroundStyle(.white, NoctGalleryTheme.accent)
                        .padding(6).background(.black.opacity(0.35), in: Circle()).padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if asset.kind == .video || asset.originalKind != nil {
                    Label(asset.kind == .video ? asset.durationLabel : asset.mediaTitle,
                          systemImage: asset.kind == .video ? "video.fill" : "photo.on.rectangle")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        .padding(6).background(.black.opacity(0.65), in: Capsule()).padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func toggleSelection(_ id: String) {
        if selection.contains(id) { selection.remove(id) }
        else if selection.count < 500 { selection.insert(id) }
    }

    private struct BatchDeletion {
        let ids: Set<String>
        let hiddenCount: Int

        var title: String {
            if hiddenCount > 0 {
                return "Delete \(ids.count) private items, including \(hiddenCount) outside this view?"
            }
            return ids.count == 1 ? "Delete 1 private item?" : "Delete \(ids.count) private items?"
        }
    }

    private func selectionBar(visibleSelection: Set<String>) -> some View {
        let hiddenCount = selection.count - visibleSelection.count
        return VStack(alignment: .leading, spacing: 8) {
            if hiddenCount > 0 {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("\(hiddenCount) selected outside this view").foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("Deselect Hidden") { selection = visibleSelection }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(hiddenCount) selected outside this view").foregroundStyle(.secondary)
                        Button("Deselect Hidden") { selection = visibleSelection }
                    }
                }
                .font(.footnote)
            }
            HStack(spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(selection.count) selected")
                    if selection.count > 20 { Text("Share up to 20 at a time").font(.caption2) }
                }.font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if batchBusy { ProgressView() }
                Button("Share", systemImage: "square.and.arrow.up") { model.beginShare(selectedAssets) }
                    .labelStyle(.iconOnly).disabled(selection.count > 20)
                if source == .privateLibrary {
                    Menu {
                        Button("Albums & Tags", systemImage: "folder") { showsOrganize = true }
                        Button("Favorite", systemImage: "heart") { Task { await model.organize(selection, edit: .favorite(true)) } }
                        Button("Remove Favorite", systemImage: "heart.slash") { Task { await model.organize(selection, edit: .favorite(false)) } }
                        if model.organization.textSearchEnabled == true {
                            Button("Read Text in Selection", systemImage: "text.viewfinder") { model.indexText(ids: selection) }
                        }
                    } label: { Label("Organize", systemImage: "folder").labelStyle(.iconOnly) }
                    Button("Delete", systemImage: "trash", role: .destructive) {
                        pendingDeletion = BatchDeletion(ids: selection, hiddenCount: hiddenCount)
                    }.labelStyle(.iconOnly)
                } else {
                    Button("Copy to Private", systemImage: "lock.rectangle.stack") {
                        batchBusy = true
                        Task { await model.copyPhotosToPrivate(selectedAssets); batchBusy = false }
                    }.labelStyle(.iconOnly).disabled(selection.count > 20)
                }
            }
        }
        .disabled(selection.isEmpty || batchBusy || model.isProcessing || model.isOrganizing)
        .padding(16).background(.regularMaterial)
    }
}

struct PrivateGalleryView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Binding var entryAction: GalleryPrivateEntryAction?

    init(entryAction: Binding<GalleryPrivateEntryAction?> = .constant(nil)) {
        _entryAction = entryAction
    }

    var body: some View {
        Group {
            if model.privateUnlocked { GalleryView(source: .privateLibrary, entryAction: $entryAction).id(model.privateGeneration) }
            else {
                NavigationStack {
                    ContentUnavailableView {
                        Label("Private Gallery", systemImage: "lock.rectangle.stack")
                    } description: {
                        Text("Encrypted photos and videos, kept on this device and excluded from backups.")
                    } actions: {
                        Button { Task { await model.unlockPrivate() } } label: {
                            if model.isUnlocking { ProgressView() }
                            else { Label("Unlock Private", systemImage: "lock.open") }
                        }
                        .buttonStyle(.borderedProminent).disabled(model.isUnlocking || model.isResetting)
                        .accessibilityIdentifier("private.unlock")
                    }
                    .navigationTitle("Private")
                }
            }
        }
    }
}

struct PhotoThumbnailView: View {
    @EnvironmentObject private var model: GalleryViewModel
    let asset: PhotoAssetRecord
    var targetSize = CGSize(width: 500, height: 500)
    var contentMode: ContentMode = .fill
    private struct Request: Equatable {
        let asset: PhotoAssetRecord
        let targetSize: CGSize
        let recipe: GalleryPhotoEdits?
        let generation: UUID
        let available: Bool
    }
    private struct Result {
        let request: Request
        let image: UIImage?
    }
    @State private var result: Result?

    var body: some View {
        let request = Request(asset: asset, targetSize: targetSize, recipe: model.organization.items[asset.id]?.photoEdits,
                              generation: model.privateGeneration, available: asset.source == .photos ? model.canReadLibrary : model.privateUnlocked)
        GeometryReader { proxy in
            ZStack {
                Rectangle().fill(.quaternary)
                if let result, result.request == request {
                    if let image = result.image {
                        Image(uiImage: image).resizable().aspectRatio(contentMode: contentMode)
                            .frame(width: proxy.size.width, height: proxy.size.height).clipped()
                    } else { Image(systemName: "photo").foregroundStyle(.secondary) }
                }
                else { ProgressView().controlSize(.small) }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }
        .clipped()
        .task(id: request) {
            let image = await model.thumbnail(for: asset, targetSize: targetSize)
            guard !Task.isCancelled else { return }
            result = Result(request: request, image: image)
        }
        .onDisappear { result = nil }
    }
}
