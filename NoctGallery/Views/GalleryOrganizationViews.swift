import SwiftUI

struct GalleryAlbumsView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var editingID: UUID?
    @State private var naming = false
    @State private var deleting: GalleryAlbum?
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.organization.albums) { album in
                        HStack {
                            Label(album.name, systemImage: "folder")
                            Spacer()
                            Text("\(model.organization.items.values.filter { $0.albumIDs.contains(album.id) }.count)")
                                .foregroundStyle(.secondary)
                            Menu {
                                Button("Rename") { editingID = album.id; name = album.name; naming = true }
                                Button("Delete Album", role: .destructive) { deleting = album }
                            } label: { Image(systemName: "ellipsis.circle").padding(6) }
                                .accessibilityLabel("Options for \(album.name)")
                        }
                    }
                    Button("New Album", systemImage: "folder.badge.plus") { editingID = nil; name = ""; naming = true }
                } footer: { Text("Albums and tags are encrypted with your private gallery. Deleting an album keeps its media.") }
            }
            .disabled(model.isOrganizing)
            .navigationTitle("Albums").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .alert(editingID == nil ? "New Album" : "Rename Album", isPresented: $naming) {
                TextField("Album name", text: $name).autocorrectionDisabled()
                Button("Cancel", role: .cancel) { }
                Button("Save") { Task { await model.saveAlbum(id: editingID, name: name) } }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.count > 80)
            }
            .confirmationDialog("Delete album?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
                Button("Delete Album", role: .destructive) {
                    if let id = deleting?.id { Task { await model.deleteAlbum(id) } }
                    deleting = nil
                }
            } message: { Text("The photos and videos stay in your private gallery.") }
        }
    }
}

struct GalleryOrganizeView: View {
    @EnvironmentObject private var model: GalleryViewModel
    @Environment(\.dismiss) private var dismiss
    let ids: Set<String>
    @State private var tags = ""
    @State private var showsAlbums = false
    @State private var loaded = false
    @State private var replacingTags = false
    @State private var confirmsTags = false
    @State private var tagStatus: String?

    private var addingTags: Bool { ids.count > 1 && !replacingTags }

    var body: some View {
        let values = try? GalleryOrganization.tags(from: tags)
        NavigationStack {
            Form {
                Section("Albums") {
                    ForEach(model.organization.albums) { album in
                        let count = ids.filter { model.organization.items[$0]?.albumIDs.contains(album.id) == true }.count
                        Button {
                            Task { await model.organize(ids, edit: count == ids.count ? .removeFromAlbum(album.id) : .addToAlbum(album.id)) }
                        } label: {
                            HStack {
                                Text(album.name).foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: count == ids.count ? "checkmark.circle.fill" : count > 0 ? "minus.circle.fill" : "circle")
                            }
                        }
                        .accessibilityValue(count == ids.count ? "Included" : count > 0 ? "Some items" : "Not included")
                    }
                    Button("Manage Albums", systemImage: "folder.badge.plus") { showsAlbums = true }
                }
                Section {
                    if ids.count > 1 {
                        Picker("Tag action", selection: $replacingTags) {
                            Text("Add").tag(false)
                            Text("Replace").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("organize.tagAction")
                    }
                    TextField("travel, family, documents", text: $tags, axis: .vertical)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityLabel("Tags separated by commas")
                    Button(tagActionTitle(clearing: values?.isEmpty == true)) {
                        if replacingTags { confirmsTags = true } else { saveTags() }
                    }
                    .disabled(values == nil || (addingTags && values?.isEmpty == true) || tagStatus != nil)
                    .accessibilityIdentifier("organize.saveTags")
                    if let tagStatus { Label(tagStatus, systemImage: "checkmark.circle").foregroundStyle(.green) }
                } header: { Text("Tags") } footer: {
                    Text(addingTags
                         ? "Separate tags with commas. Each item keeps its current tags and can hold up to 32 tags of 40 characters each."
                         : "Enter up to 32 comma-separated tags of 40 characters each. Leave the field empty to clear the tags.")
                }
            }
            .disabled(model.isOrganizing)
            .navigationTitle(ids.count == 1 ? "Albums & Tags" : "Organize \(ids.count) Items")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear {
                if !loaded {
                    if ids.count == 1, let id = ids.first { tags = model.organization.items[id]?.tags.joined(separator: ", ") ?? "" }
                    loaded = true
                }
            }
            .sheet(isPresented: $showsAlbums) { GalleryAlbumsView() }
            .onChange(of: tags) { _, _ in tagStatus = nil }
            .onChange(of: replacingTags) { _, _ in tagStatus = nil }
            .confirmationDialog(values?.isEmpty == true ? "Clear all tags on \(ids.count) items?" : "Replace all tags on \(ids.count) items?",
                                isPresented: $confirmsTags, titleVisibility: .visible) {
                Button(values?.isEmpty == true ? "Clear Tags" : "Replace Tags", role: .destructive) { saveTags() }
            }
        }
    }

    private func tagActionTitle(clearing: Bool) -> String {
        if ids.count == 1 { return "Save Tags" }
        if addingTags { return "Add Tags to \(ids.count) Items" }
        return clearing ? "Clear Tags on \(ids.count) Items" : "Replace Tags on \(ids.count) Items"
    }

    private func saveTags() {
        guard let values = try? GalleryOrganization.tags(from: tags) else { return }
        let edit: GalleryOrganizationEdit = addingTags ? .addTags(values) : .tags(values)
        let message = addingTags ? "Tags added" : (values.isEmpty ? "Tags cleared" : "Tags saved")
        Task {
            if await model.organize(ids, edit: edit) { tagStatus = message }
        }
    }
}
