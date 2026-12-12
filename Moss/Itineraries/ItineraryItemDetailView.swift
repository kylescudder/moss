import SwiftUI

/// A plan shown read-only, for people who can view a shared trip but not edit it.
struct ItineraryItemDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let item: ItineraryItem
    let tripDestination: String

    var body: some View {
        NavigationStack {
            Form {
                Section("Details") {
                    LabeledContent("Type") {
                        // A Label here is laid out as two stacked values, leaving a tall empty row.
                        HStack(spacing: Theme.Spacing.sm) {
                            Image(systemName: item.kind.symbol)
                                .foregroundStyle(Theme.Colors.accent)
                            Text(item.kind.label)
                        }
                    }
                    LabeledContent("Title", value: item.title)
                    if item.kind == .transport, let mode = item.transportMode {
                        LabeledContent("Travel by", value: mode.label)
                    }
                    if let locationName = item.locationName {
                        LabeledContent(item.kind == .transport ? "From" : "Location", value: locationName)
                    }
                    if item.kind == .transport, let destinationName = item.destinationName {
                        LabeledContent("To", value: destinationName)
                    }
                }

                PlanMapSection(item: item, tripDestination: tripDestination)

                Section("When") {
                    if let startsAt = item.startsAt {
                        LabeledContent("Starts", value: startsAt.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let endsAt = item.endsAt {
                        LabeledContent("Ends", value: endsAt.formatted(date: .abbreviated, time: .shortened))
                    }
                }

                if !item.photos.isEmpty {
                    Section("Photos") {
                        PlanPhotoPreviews(photos: item.photos, isGallery: true)
                    }
                }

                if let notes = item.notes {
                    Section("Notes") {
                        Text(notes)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Plan")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
