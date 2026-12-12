import SwiftUI

struct ItineraryItemEditorView: View {
    @EnvironmentObject private var services: AppServices
    @Environment(\.dismiss) private var dismiss
    let trip: Trip
    private let itemToEdit: ItineraryItem?
    @State private var draft: ItineraryItemDraft
    @State private var isSaving = false
    @State private var isImportingPhoto = false
    @State private var showCamera = false
    @State private var selectedPhoto: PlanPhoto?
    @State private var cameraError: String?
    @State private var saveCount = 0
    @State private var travelTimeRequest: TravelTimeRequest?
    /// Identifies a new plan's map places before it is saved.
    @State private var previewID = UUID()

    init(trip: Trip, item: ItineraryItem? = nil) {
        self.trip = trip
        itemToEdit = item
        let start = trip.isActive() ? Date() : (trip.startsAt ?? Date())
        _draft = State(initialValue: item.map(ItineraryItemDraft.init(item:)) ?? ItineraryItemDraft(startsAt: start))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    Picker("Type", selection: $draft.kind) {
                        ForEach(ItineraryItemKind.allCases) { kind in
                            Label(kind.label, systemImage: kind.symbol).tag(kind)
                        }
                    }
                    TextField("Title", text: $draft.title)
                    if draft.kind == .transport {
                        LocationSearchField(title: "From", text: $draft.locationName)
                        LocationSearchField(title: "To", text: $draft.destinationName)
                        Picker("Travel by", selection: $draft.transportMode) {
                            Text("Choose a mode").tag(TransportMode?.none)
                            ForEach(TransportMode.allCases) { mode in
                                Text(mode.label).tag(Optional(mode))
                            }
                        }
                    } else {
                        LocationSearchField(title: "Location", text: $draft.locationName)
                    }
                }

                PlanMapSection(item: mapPreview, tripDestination: trip.destination, debounce: .milliseconds(700))

                Section("When") {
                    DatePicker("Starts", selection: $draft.startsAt)
                    DatePicker("Ends", selection: $draft.endsAt, in: draft.startsAt...)
                    if draft.kind == .transport {
                        Button("Calculate travel time", systemImage: "map") {
                            travelTimeRequest = draft.travelTimeRequest
                        }
                        .disabled(draft.travelTimeRequest == nil)
                        Text("Choose From, To and a travel mode to estimate your end time with Apple Maps. You can also set Ends yourself.")
                            .font(.footnote)
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                }

                Section("Notes") {
                    TextField("Confirmation numbers, addresses, reminders", text: $draft.notes, axis: .vertical)
                        .lineLimit(3...8)
                }

                PlanPhotosSection(photos: $draft.photos, isImporting: $isImportingPhoto, showCamera: $showCamera, selectedPhoto: $selectedPhoto)
                if let cameraError { Section { Text(cameraError).foregroundStyle(.red) } }

                if let message = services.itinerary.lastError {
                    Section {
                        Text(message)
                            .foregroundStyle(.red)
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle(itemToEdit == nil ? "Add a plan" : "Edit plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task { await save() }
                    }
                    .disabled(!draft.isValid || isSaving || isImportingPhoto)
                }
            }
            .onChange(of: draft.startsAt) { old, start in
                let duration = max(draft.endsAt.timeIntervalSince(old), 0)
                draft.endsAt = start.addingTimeInterval(duration)
            }
            .sheet(item: $travelTimeRequest) { request in
                TransportTravelTimeView(request: request) { duration in
                    draft.applyTravelTime(duration, for: request)
                }
            }
            .sensoryFeedback(.success, trigger: saveCount)
        }
        .fullScreenCover(item: $selectedPhoto) { PlanPhotoViewer(photos: draft.photos, selected: $0) }
        .sheet(isPresented: $showCamera) {
            PlanCameraPicker { image in
                showCamera = false
                guard let image else { return }
                isImportingPhoto = true
                Task {
                    defer { isImportingPhoto = false }
                    do {
                        guard let data = image.jpegData(compressionQuality: 0.9) else {
                            throw PlanPhoto.PhotoError.invalidImage
                        }
                        let photo = try await Task.detached(priority: .userInitiated) { try PlanPhoto.prepare(data) }.value
                        var favourite = photo
                        favourite.favoriteSlot = PlanPhoto.availableFavoriteSlot(in: draft.photos)
                        draft.photos.append(favourite)
                        cameraError = nil
                    } catch { cameraError = error.localizedDescription }
                }
            }
            .ignoresSafeArea()
        }
    }

    /// The plan as currently edited, so the map follows the location fields.
    private var mapPreview: ItineraryItem {
        let isTransport = draft.kind == .transport
        return ItineraryItem(
            id: itemToEdit?.id ?? previewID,
            tripID: trip.id,
            ownerID: trip.ownerID,
            kind: draft.kind,
            title: draft.title.nilIfBlank ?? "New plan",
            locationName: draft.locationName.nilIfBlank,
            destinationName: isTransport ? draft.destinationName.nilIfBlank : nil,
            transportMode: isTransport ? draft.transportMode : nil,
            startsAt: draft.startsAt,
            sortOrder: 0
        )
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let saved = if let itemToEdit {
            await services.itinerary.update(itemToEdit, with: draft)
        } else {
            await services.itinerary.create(draft, trip: trip)
        }
        if saved {
            saveCount += 1
            dismiss()
        }
    }
}
