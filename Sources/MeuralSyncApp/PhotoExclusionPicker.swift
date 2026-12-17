import MeuralSyncCore
import Photos
import SwiftUI

struct PhotoExclusionPicker: View {
    enum Tab: Identifiable {
        case matches, excluded
        var id: Self { self }
    }

    @Binding var instance: InstanceConfig
    @Environment(\.dismiss) private var dismiss
    @State private var exclusions: [String: String]
    let albums: [PhotoAlbumInfo]
    @State private var index: PhotoSearchIndex?
    @State private var matches: [String] = []
    @State private var query = PhotoSearch()
    @State private var showingFilters = false
    @State private var showingPlace = false
    @State private var showingAlbums = false
    @State private var preview: PreviewTarget?
    @State private var searching = false
    @State private var albumCache: [String: Set<String>] = [:]

    private struct PreviewTarget: Identifiable {
        let id: Int
        let identifiers: [String]
    }
    @State private var tab: Tab
    private var showingExcluded: Bool { tab == .excluded }
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var refresh = 0

    init(instance: Binding<InstanceConfig>, albums: [PhotoAlbumInfo], initialTab: Tab) {
        _tab = State(initialValue: initialTab)
        self.albums = albums
        _instance = instance
        var saved: [String: String] = [:]
        for identifier in instance.wrappedValue.excludedPhotoIdentifiers {
            saved[PhotoMetadata.sourceUUID(identifier)] = identifier
        }
        _exclusions = State(initialValue: saved)
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Exclude Photos").font(.title2.bold())
                    Spacer()
                    Picker("Sort", selection: $query.order) {
                        ForEach(PhotoSearch.Order.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .frame(width: 216)
                    .disabled(loading)
                    Picker("Show", selection: $tab) {
                        Text(loading ? "Matches" : "Matches (\(matches.count))").tag(Tab.matches)
                        Text("Excluded (\(exclusions.count))").tag(Tab.excluded)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 310)
                }
                if !showingExcluded {
                    searchBar
                }
                Text("Click to preview. Use the corner button to exclude or allow a photo.")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            .padding()
            Divider()
            if showingExcluded {
                let saved = Array(exclusions.values)
                grid(index?.sortedExclusions(saved, order: query.order) ?? saved.sorted(), empty: "No Excluded Photos")
            } else if loading {
                ProgressView("Finding matching photos…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                ContentUnavailableView {
                    Label("Couldn’t Load Photos", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                } actions: {
                    Button("Try Again") { refresh += 1 }
                }
            } else {
                grid(matches, empty: searching ? "Searching…" : "No Photos Match These Filters")
            }
            Divider()
            HStack {
                Text("\(exclusions.count) excluded").foregroundStyle(.secondary)
                if searching { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") {
                    instance.excludedPhotoIdentifiers = exclusions.values.sorted()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(minWidth: 730, idealWidth: 900, minHeight: 460, idealHeight: 640)
        .sheet(item: $preview) { target in
            PhotoPreview(identifiers: target.identifiers, photos: index?.photos ?? [:],
                         exclusions: $exclusions, position: target.id)
        }
        .task(id: refresh) {
            loading = true
            errorMessage = nil
            do {
                let built = try await Self.buildIndex(options: instance.photoQueryOptions(), aliases: instance.captionPersonAliases)
                index = built
                matches = try await Self.search(built, query: query, members: nil)
            } catch {
                errorMessage = error.localizedDescription
            }
            loading = false
        }
        .task(id: query) {
            guard let index else { return }
            searching = true
            do {
                try await Task.sleep(for: .milliseconds(150))
                var members: Set<String>?
                if let id = query.albumID {
                    if albumCache[id] == nil { albumCache[id] = await Self.albumMembers(id) }
                    members = albumCache[id]
                }
                let results = try await Self.search(index, query: query, members: members)
                try Task.checkCancellation()
                matches = results
                searching = false
            } catch is CancellationError {
                return
            } catch {
                searching = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            TextField("People, dates, times, portrait…", text: $query.text)
                .textFieldStyle(.roundedBorder)
                .help("Combine words, e.g. Alice Friday morning, June 2025, 2025-06-12, 14:30 or landscape. Use Place to find towns and landmarks.")
            Button {
                showingAlbums = true
            } label: {
                Label(albums.first { $0.id == query.albumID }?.title ?? "Album", systemImage: "rectangle.stack")
                    .lineLimit(1).frame(maxWidth: 125)
            }
            .popover(isPresented: $showingAlbums) {
                AlbumSearch(albums: albums, selected: $query.albumID)
            }
            Button {
                showingPlace = true
            } label: {
                Label(query.place?.name ?? "Place…", systemImage: "mappin.and.ellipse")
                    .lineLimit(1).frame(maxWidth: 120)
            }
            .help(query.place.map { "Within \(query.radiusMiles.formatted()) mi of \($0.name)" } ?? "Search towns, landmarks and addresses")
            .popover(isPresented: $showingPlace) { PlaceSearch(query: $query) }
            Button {
                showingFilters = true
            } label: {
                Label("Filters", systemImage: query.start != nil || query.end != nil || query.favoritesOnly ? "line.3.horizontal.decrease.circle.fill" : "slider.horizontal.3")
            }
            .popover(isPresented: $showingFilters) {
                VStack(alignment: .leading, spacing: 12) {
                    Toggle("Favorites only", isOn: $query.favoritesOnly)
                    Divider()
                    dateFilter("From", date: $query.start)
                    dateFilter("Through", date: $query.end, endOfDay: true)
                    if let start = query.start, let end = query.end, start > end {
                        Text("End must be after start.").foregroundStyle(.orange)
                    }
                    Text("Search by weekday, morning, afternoon, evening, night, portrait, landscape or square.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding().frame(width: 360)
            }
            if query.isActive {
                Button {
                    var cleared = PhotoSearch()
                    cleared.order = query.order
                    query = cleared
                } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help("Clear all filters")
            }
        }
        .disabled(loading)
    }

    private func dateFilter(_ label: String, date: Binding<Date?>, endOfDay: Bool = false) -> some View {
        HStack {
            Toggle(label, isOn: Binding(
                get: { date.wrappedValue != nil },
                set: { enabled in
                    let today = Calendar.current.startOfDay(for: Date())
                    let lastMinute = Calendar.current.date(byAdding: .day, value: 1, to: today)?.addingTimeInterval(-60)
                    date.wrappedValue = enabled ? (endOfDay ? lastMinute : today) : nil
                }
            ))
            Spacer()
            if date.wrappedValue != nil {
                DatePicker(label, selection: Binding(
                    get: { date.wrappedValue ?? Date() },
                    set: { date.wrappedValue = Calendar.current.dateInterval(of: .minute, for: $0)?.start }
                ), displayedComponents: [.date, .hourAndMinute]).labelsHidden()
            }
        }
    }

    nonisolated private static func buildIndex(options: PhotosQueryOptions, aliases: [String: String]) async throws -> PhotoSearchIndex {
        let geocoder = LocationGeocoder()
        let photos = try await PhotoKitLibrary(geocoder: geocoder).queryPhotos(options: options)
        try Task.checkCancellation()
        return await PhotoSearchIndex(geocoder.cachedLocations(for: photos), aliases: aliases)
    }

    nonisolated private static func search(_ index: PhotoSearchIndex, query: PhotoSearch, members: Set<String>?) async throws -> [String] {
        try index.results(for: query, albumMembers: members)
    }

    nonisolated private static func albumMembers(_ id: String) async -> Set<String> {
        guard let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else { return [] }
        let assets = PHAsset.fetchAssets(in: album, options: nil)
        var members = Set<String>()
        assets.enumerateObjects { asset, _, _ in members.insert(asset.localIdentifier) }
        return members
    }

    private func sortBadge(_ photo: PhotoMetadata) -> some View {
        Group {
            switch query.order {
            case .lowestScore, .highestScore:
                Text("Score \(photo.curationScore, format: .number.precision(.fractionLength(2)))")
            case .resolution:
                Text("\(photo.width.formatted()) × \(photo.height.formatted())")
            case .people:
                Label("\(photo.persons.count)", systemImage: "person.2.fill")
            case .favorites:
                if photo.isFavorite { Image(systemName: "heart.fill") }
            case .oldest, .newest:
                Text(photo.date, format: .dateTime.month(.abbreviated).day().year())
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .background(.black.opacity(0.65), in: Capsule())
        .padding(6)
    }

    @ViewBuilder
    private func grid(_ identifiers: [String], empty: String) -> some View {
        if identifiers.isEmpty {
            ContentUnavailableView(empty, systemImage: "photo.on.rectangle")
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 8)], spacing: 8) {
                    ForEach(identifiers, id: \.self) { identifier in
                        let key = PhotoMetadata.sourceUUID(identifier)
                        let excluded = exclusions[key] != nil
                        Button {
                            if let position = identifiers.firstIndex(of: identifier) {
                                preview = PreviewTarget(id: position, identifiers: identifiers)
                            }
                        } label: {
                            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { PickerImage(identifier: identifier, large: false) }
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    if excluded { RoundedRectangle(cornerRadius: 8).strokeBorder(.orange, lineWidth: 3) }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Preview photo")
                        .overlay(alignment: .bottomLeading) {
                            if let photo = index?.photos[identifier] {
                                sortBadge(photo)
                                    .allowsHitTesting(false)
                            }
                        }
                        .overlay(alignment: .topTrailing) {
                            Button { exclusions[key] = excluded ? nil : identifier } label: {
                                Image(systemName: excluded ? "minus.circle.fill" : "circle")
                                    .font(.title2).foregroundStyle(excluded ? Color.orange : Color.white)
                                    .background(.black.opacity(0.45), in: Circle())
                                    .padding(6).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(excluded ? "Allow again" : "Exclude photo")
                        }
                    }
                }
                .padding()
            }
            .id(showingExcluded ? "excluded" : identifiers.first ?? "empty")
        }
    }
}

private struct PickerImage: View {
    let identifier: String
    let large: Bool
    @State private var image: CGImage?
    @State private var unavailable = false
    @State private var requestID = PHInvalidImageRequestID

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        .aspectRatio(contentMode: large ? .fit : .fill)
                } else if unavailable {
                    Text("Unavailable\n\(identifier.prefix(8))").multilineTextAlignment(.center).font(.caption)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .task(id: identifier) {
                guard image == nil else { return }
                let asset = await Self.asset(for: identifier)
                guard !Task.isCancelled else { return }
                guard let asset else {
                    unavailable = true
                    return
                }
                let options = PHImageRequestOptions()
                options.isNetworkAccessAllowed = true
                options.deliveryMode = .highQualityFormat
                options.resizeMode = .exact
                let size: CGFloat = large ? 2200 : 480
                requestID = PHImageManager.default().requestImage(
                    for: asset, targetSize: CGSize(width: size, height: size),
                    contentMode: large ? .aspectFit : .aspectFill, options: options
                ) { @Sendable result, info in
                    guard info?[PHImageCancelledKey] as? Bool != true else { return }
                    let bitmap = result?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                    Task { @MainActor in
                        image = bitmap
                        unavailable = bitmap == nil
                    }
                }
            }
            .onDisappear {
                if requestID != PHInvalidImageRequestID {
                    PHImageManager.default().cancelImageRequest(requestID)
                    requestID = PHInvalidImageRequestID
                }
                image = nil
            }
    }

    nonisolated private static func asset(for identifier: String) async -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
    }
}

private struct PhotoPreview: View {
    let identifiers: [String]
    let photos: [String: PhotoMetadata]
    @Binding var exclusions: [String: String]
    @State var position: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let identifier = identifiers[position]
        let key = PhotoMetadata.sourceUUID(identifier)
        let excluded = exclusions[key] != nil
        VStack(spacing: 12) {
            HStack {
                Button { position -= 1 } label: { Image(systemName: "chevron.left") }
                    .keyboardShortcut(.leftArrow, modifiers: []).disabled(position == 0)
                Text("\(position + 1) of \(identifiers.count)").monospacedDigit()
                Button { position += 1 } label: { Image(systemName: "chevron.right") }
                    .keyboardShortcut(.rightArrow, modifiers: []).disabled(position + 1 == identifiers.count)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            PickerImage(identifier: identifier, large: true)
                .id(identifier)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                if let photo = photos[identifier] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(photo.date.formatted(date: .long, time: .shortened)).font(.headline)
                        Text("Score \(photo.curationScore, format: .number.precision(.fractionLength(2))) · \(photo.width.formatted()) × \(photo.height.formatted())")
                            .font(.caption).foregroundStyle(.secondary)
                        Text((photo.persons + [photo.placeName].compactMap { $0 }).joined(separator: " · "))
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                    if photo.isFavorite { Image(systemName: "heart.fill").foregroundStyle(.pink) }
                }
                Spacer()
                Button(excluded ? "Allow Again" : "Exclude Photo") {
                    exclusions[key] = excluded ? nil : identifier
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(minWidth: 600, idealWidth: 860, minHeight: 400, idealHeight: 650)
    }
}

private struct AlbumSearch: View {
    let albums: [PhotoAlbumInfo]
    @Binding var selected: String?
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading) {
            TextField("Search albums", text: $text)
            Button("All Albums") { selected = nil; dismiss() }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(albums.filter { text.isEmpty || $0.title.localizedStandardContains(text) }) { album in
                        Button {
                            selected = album.id
                            dismiss()
                        } label: {
                            HStack {
                                Text(album.title)
                                Spacer()
                                if selected == album.id { Image(systemName: "checkmark") }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding().frame(width: 290, height: 320)
    }
}
