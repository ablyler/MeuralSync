import MapKit
import MeuralSyncCore
import SwiftUI

@MainActor
@Observable
private final class PlaceSuggestions: NSObject, @preconcurrency MKLocalSearchCompleterDelegate {
    private let completer = MKLocalSearchCompleter()
    private(set) var results: [MKLocalSearchCompletion] = []
    private(set) var loading = false
    var message: String?

    override init() {
        super.init()
        completer.delegate = self
        completer.region = MKCoordinateRegion(MKMapRect.world)
        completer.resultTypes = [.address, .pointOfInterest]
        if #available(macOS 15, *) {
            completer.resultTypes.insert(.physicalFeature)
        }
    }

    func update(_ text: String) {
        let fragment = text.trimmingCharacters(in: .whitespacesAndNewlines)
        results = []
        message = nil
        loading = !fragment.isEmpty
        if fragment.isEmpty { completer.cancel() }
        completer.queryFragment = fragment
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard !completer.queryFragment.isEmpty else { return }
        loading = false
        results = completer.results
        message = results.isEmpty ? "No places found. Try adding a state or country." : nil
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        guard !completer.queryFragment.isEmpty else { return }
        loading = false
        message = "Couldn’t load suggestions. Check your connection and try again."
    }
}

struct PlaceSearch: View {
    @Binding var query: PhotoSearch
    @Environment(\.dismiss) private var dismiss
    @State private var suggestions = PlaceSuggestions()
    @State private var text = ""
    @State private var selection: MKLocalSearchCompletion?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Search places").font(.headline)
                Spacer()
                if suggestions.loading || selection != nil { ProgressView().controlSize(.small) }
            }
            TextField("Town, landmark or address", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onChange(of: text) { _, value in suggestions.update(value) }
                .onAppear { focused = true }
            Picker("Within", selection: $query.radiusMiles) {
                ForEach([0.25, 0.5, 1, 2, 5, 10, 25, 50, 100], id: \.self) { miles in
                    Text(miles == 1 ? "1 mile" : "\(miles.formatted()) miles").tag(miles)
                }
            }
            if let place = query.place {
                HStack {
                    Label(place.name, systemImage: "mappin.circle.fill").lineLimit(2)
                    Spacer()
                    Button("Clear") { query.place = nil; dismiss() }
                }
            }
            if let message = suggestions.message {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !suggestions.results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions.results, id: \.self) { result in
                            Button {
                                selection = result
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(result.title).fontWeight(.medium)
                                    if !result.subtitle.isEmpty {
                                        Text(result.subtitle).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(height: 220)
            }
            Text("Apple Maps suggests places as you type. Photos with GPS data are filtered on this Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 360)
        .disabled(selection != nil)
        .task(id: selection) {
            guard let selection else { return }
            do {
                let coordinate = try await resolve(selection)
                try Task.checkCancellation()
                let name = [selection.title, selection.subtitle].filter { !$0.isEmpty }.joined(separator: ", ")
                query.place = .init(name: name, latitude: coordinate.latitude, longitude: coordinate.longitude)
                dismiss()
            } catch {
                guard !Task.isCancelled else { return }
                suggestions.message = "Couldn’t locate this place. Try again or choose a different result."
                self.selection = nil
            }
        }
    }

    // Older MapKit SDKs don't mark the response Sendable. Only pass the coordinates back to the UI.
    private func resolve(_ completion: MKLocalSearchCompletion) async throws -> CLLocationCoordinate2D {
        let search = MKLocalSearch(request: .init(completion: completion))
        return try await withCheckedThrowingContinuation { continuation in
            search.start { response, error in
                guard let item = response?.mapItems.first else {
                    continuation.resume(throwing: error ?? MKError(.placemarkNotFound))
                    return
                }
                #if compiler(>=6.2)
                if #available(macOS 26, *) {
                    continuation.resume(returning: item.location.coordinate)
                    return
                }
                #endif
                continuation.resume(returning: item.placemark.coordinate)
            }
        }
    }
}
