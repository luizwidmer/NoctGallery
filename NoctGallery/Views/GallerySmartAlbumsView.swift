import SwiftUI

struct GallerySmartAlbumsView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    let openAlbum: (GallerySmartAlbum) -> Void
    @State private var draft: GallerySmartAlbum?
    @State private var pendingDeletion: GallerySmartAlbum?
    @State private var failure: String?

    private var albums: [GallerySmartAlbum] { model.organization.savedSmartAlbums }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(albums) { album in
                        HStack {
                            Button {
                                dismiss()
                                openAlbum(album)
                            } label: {
                                Label(album.name, systemImage: "line.3.horizontal.decrease.circle")
                                    .foregroundStyle(.primary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            Menu {
                                Button("Edit Name & Rules", systemImage: "slider.horizontal.3") { draft = album }
                                Button("Delete Smart Album", systemImage: "trash", role: .destructive) { pendingDeletion = album }
                            } label: {
                                Image(systemName: "ellipsis.circle").padding(6)
                            }
                            .accessibilityLabel("Options for \(album.name)")
                        }
                    }
                    Button("New Smart Album", systemImage: "folder.badge.plus") {
                        draft = GallerySmartAlbum(name: "", rules: .init())
                    }
                    .disabled(albums.count >= GallerySmartAlbum.maximumCount)
                } footer: {
                    Text(albums.count >= GallerySmartAlbum.maximumCount
                         ? "You’ve reached the limit of \(GallerySmartAlbum.maximumCount) Smart Albums."
                         : "Smart Albums collect matching private items automatically. The names and rules are stored in your encrypted library.")
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .disabled(model.isOrganizing || model.isProcessing)
            .navigationTitle("Smart Albums")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $draft) { album in
                GallerySmartAlbumEditor(album: album, isNew: !albums.contains(where: { $0.id == album.id }))
            }
            .confirmationDialog("Delete Smart Album?", isPresented: Binding(
                get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
            ), titleVisibility: .visible, presenting: pendingDeletion) { album in
                Button("Delete Smart Album", role: .destructive) {
                    pendingDeletion = nil
                    Task {
                        failure = nil
                        do { try await model.editSmartAlbums(.delete(album.id)) }
                        catch is CancellationError { }
                        catch { failure = "Couldn’t delete the Smart Album. Try again." }
                    }
                }
            } message: { _ in
                Text("The photos and videos stay in your private library.")
            }
        }
    }
}

struct GallerySmartAlbumEditor: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.calendar) private var calendar
    @State private var album: GallerySmartAlbum
    @State private var failure: String?
    private let isNew: Bool
    private let didSave: (GallerySmartAlbum) -> Void

    init(album: GallerySmartAlbum, isNew: Bool, didSave: @escaping (GallerySmartAlbum) -> Void = { _ in }) {
        _album = State(initialValue: album)
        self.isNew = isNew
        self.didSave = didSave
    }

    private var normalizedAlbum: GallerySmartAlbum {
        var value = album
        value.name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.rules.query = value.rules.query.trimmingCharacters(in: .whitespacesAndNewlines)
        value.rules.tag = value.rules.tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return value
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") {
                    TextField("Smart Album name", text: $album.name)
                }
                Section {
                    LabeledContent("Search") {
                        TextField("Words or scopes", text: $album.rules.query)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .accessibilityLabel("Search words or scopes")
                    }
                    LabeledContent("Tag") {
                        TextField("Exact tag", text: $album.rules.tag)
                            .multilineTextAlignment(.trailing)
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                    }
                    Toggle("Favorites only", isOn: $album.rules.favoritesOnly)
                    Picker("Source album", selection: $album.rules.albumID) {
                        Text("Any album").tag(Optional<UUID>.none)
                        if let id = album.rules.albumID, !model.organization.albums.contains(where: { $0.id == id }) {
                            Text("Deleted album").tag(Optional(id))
                        }
                        ForEach(model.organization.albums) { Text($0.name).tag(Optional($0.id)) }
                    }
                } header: {
                    Text("Library rules")
                } footer: {
                    Text("Items must match every rule you set. Search phrases like “this month” follow your calendar.")
                }
                Section("Media rules") {
                    Picker("Media", selection: $album.rules.kind) {
                        Text("Photos & videos").tag(Optional<GalleryMediaKind>.none)
                        Text("Photos").tag(Optional(GalleryMediaKind.photo))
                        Text("Videos").tag(Optional(GalleryMediaKind.video))
                    }
                    Picker("Format", selection: $album.rules.format) {
                        ForEach(GalleryFormatFilter.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Minimum video length", selection: $album.rules.minimumDuration) {
                        Text("Any length").tag(0.0)
                        Text("30 seconds").tag(30.0)
                        Text("1 minute").tag(60.0)
                        Text("5 minutes").tag(300.0)
                    }
                    Toggle("Limit capture dates", isOn: limitsDates)
                    if let dates = album.rules.captureDates {
                        let lastDay = dates.end.addingTimeInterval(-1)
                        DatePicker("From", selection: startDate, in: ...lastDay, displayedComponents: .date)
                        DatePicker("Through", selection: endDate, in: dates.start..., displayedComponents: .date)
                    }
                }
                Section("Sort") {
                    Picker("Order", selection: $album.rules.sort) {
                        ForEach(GallerySort.allCases) { Text($0.title).tag($0) }
                    }
                }
                if let failure { Text(failure).foregroundStyle(.red) }
            }
            .disabled(model.isOrganizing || model.isProcessing)
            .navigationTitle(isNew ? "New Smart Album" : "Edit Smart Album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(model.isOrganizing || model.isProcessing || (try? normalizedAlbum.validated()) == nil)
                }
            }
            .interactiveDismissDisabled(model.isOrganizing)
        }
    }

    private var limitsDates: Binding<Bool> {
        Binding(get: { album.rules.captureDates != nil }, set: { enabled in
            let today = Date()
            let start = calendar.date(byAdding: .day, value: -30, to: today) ?? today
            album.rules.captureDates = enabled ? GallerySmartAlbumRules.dateWindow(from: start, through: today, calendar: calendar) : nil
        })
    }

    private var startDate: Binding<Date> {
        Binding(get: { album.rules.captureDates?.start ?? Date() }, set: { date in
            guard let range = album.rules.captureDates else { return }
            album.rules.captureDates = GallerySmartAlbumRules.dateWindow(
                from: date, through: range.end.addingTimeInterval(-1), calendar: calendar
            )
        })
    }

    private var endDate: Binding<Date> {
        Binding(get: { album.rules.captureDates?.end.addingTimeInterval(-1) ?? Date() }, set: { date in
            guard let start = album.rules.captureDates?.start else { return }
            album.rules.captureDates = GallerySmartAlbumRules.dateWindow(from: start, through: date, calendar: calendar)
        })
    }

    private func save() {
        let value = normalizedAlbum
        Task {
            failure = nil
            do {
                try await model.editSmartAlbums(.save(value, replacing: !isNew))
                dismiss()
                didSave(value)
            } catch is CancellationError {
            } catch {
                failure = "Couldn’t save the Smart Album. Try again."
            }
        }
    }
}
