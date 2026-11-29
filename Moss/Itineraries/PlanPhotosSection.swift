import AVFoundation
import PhotosUI
import QuickLook
import SwiftUI

struct PlanPhotosSection: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var photos: [PlanPhoto]
    @Binding var isImporting: Bool
    @State private var selection: [PhotosPickerItem] = []
    @Binding var showCamera: Bool
    @State private var errorMessage: String?
    @State private var photoToRemove: PlanPhoto?
    @Binding var selectedPhoto: PlanPhoto?

    var body: some View {
        Section {
            if !photos.isEmpty {
                ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
                    let layout = dynamicTypeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.md))
                        : AnyLayout(HStackLayout(spacing: Theme.Spacing.lg))
                    layout {
                        Button { selectedPhoto = photo } label: {
                            PlanPhotoThumbnail(photo: photo)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("View photo \(index + 1)")

                        Button {
                            guard let position = photos.firstIndex(where: { $0.id == photo.id }) else { return }
                            photos[position].favoriteSlot = photo.favoriteSlot == nil
                                ? PlanPhoto.availableFavoriteSlot(in: photos) : nil
                        } label: {
                            Label(photo.favoriteSlot == nil ? "Favourite" : "Favourited",
                                  systemImage: photo.favoriteSlot == nil ? "star" : "star.fill")
                                .font(.body.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(photo.favoriteSlot == nil ? "Favourite photo \(index + 1)" : "Unfavourite photo \(index + 1)")
                        .accessibilityValue(photo.favoriteSlot == nil ? "Not a favourite" : "Favourite")
                        .disabled(isImporting || (photo.favoriteSlot == nil && PlanPhoto.availableFavoriteSlot(in: photos) == nil))

                        Menu {
                            Button("Remove photo", systemImage: "trash", role: .destructive) {
                                photoToRemove = photo
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(minWidth: 44, minHeight: 52)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("More options for photo \(index + 1)")
                        .disabled(isImporting)
                    }
                }
            }
            Group {
                PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
                    Label("Choose from photo library", systemImage: "photo.on.rectangle")
                }
                .disabled(isImporting)
                Button("Take a photo", systemImage: "camera") {
                    Task { await openCamera() }
                }
                .disabled(isImporting || !UIImagePickerController.isSourceTypeAvailable(.camera))
            }
            if isImporting { ProgressView("Adding photo…") }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
            }
        } header: {
            Text("Photos (\(photos.count))")
        } footer: {
            Text("Mark up to three photos as favourites to show them in plan rows. Add as many photos as you like. Images are resized for offline access and shared with anyone who can view this trip. Save the plan to keep your changes.")
        }
        .alert("Remove photo?", isPresented: Binding(
            get: { photoToRemove != nil },
            set: { if !$0 { photoToRemove = nil } }
        )) {
            Button("Remove photo", role: .destructive) {
                if let photoToRemove {
                    photos.removeAll { $0.id == photoToRemove.id }
                }
                photoToRemove = nil
            }
            Button("Cancel", role: .cancel) { photoToRemove = nil }
        } message: {
            Text("This photo will be removed from the plan when you save your changes.")
        }
        .onChange(of: selection) { _, items in
            guard !items.isEmpty else { return }
            isImporting = true
            errorMessage = nil
            Task {
                defer { isImporting = false; selection = [] }
                for item in items {
                    do {
                        guard let data = try await item.loadTransferable(type: Data.self) else {
                            throw PlanPhoto.PhotoError.invalidImage
                        }
                        try await append(data)
                    } catch {
                        errorMessage = "Some photos couldn't be loaded. Download them to your device or choose other images."
                    }
                }
            }
        }
    }

    @MainActor private func append(_ data: Data) async throws {
        var photo = try await Task.detached(priority: .userInitiated) { try PlanPhoto.prepare(data) }.value
        photo.favoriteSlot = PlanPhoto.availableFavoriteSlot(in: photos)
        photos.append(photo)
    }

    @MainActor private func openCamera() async {
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        if allowed { showCamera = true }
        else { errorMessage = "Camera access is off. Enable it in Settings to take a photo, or choose one from your photo library." }
    }
}

struct PlanPhotoThumbnail: View {
    let photo: PlanPhoto
    var body: some View {
        if let image = UIImage(data: photo.jpeg) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm))
        }
    }
}

struct PlanPhotoPreviews: View {
    let photos: [PlanPhoto]
    var isGallery = false
    @State private var selectedPhoto: PlanPhoto?

    var body: some View {
        Group {
            if isGallery {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 72))], spacing: Theme.Spacing.md) {
                    photoButtons
                }
            } else {
                HStack(spacing: Theme.Spacing.sm) { photoButtons }
                    .frame(maxWidth: .infinity)
            }
        }
        .fullScreenCover(item: $selectedPhoto) { PlanPhotoViewer(photos: photos, selected: $0) }
    }
    private var photoButtons: some View {
        ForEach(Array(photos.enumerated()), id: \.element.id) { index, photo in
            Button { selectedPhoto = photo } label: {
                PlanPhotoThumbnail(photo: photo)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("View photo \(index + 1)")
        }
    }
}

/// Let iOS handle aspect-fit centring, zooming, swiping between photos, sharing and dismissal.
struct PlanPhotoViewer: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let photos: [PlanPhoto]
    let selected: PlanPhoto

    func makeCoordinator() -> Coordinator { Coordinator(photos: photos, dismiss: { dismiss() }) }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.currentPreviewItemIndex = photos.firstIndex { $0.id == selected.id } ?? 0
        // SwiftUI hosts this controller, so supply the modal dismissal button.
        controller.navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: context.coordinator, action: #selector(Coordinator.close)
        )
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        private let directory: URL
        private let urls: [URL]
        private let dismiss: () -> Void

        init(photos: [PlanPhoto], dismiss: @escaping () -> Void = {}) {
            self.dismiss = dismiss
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            self.directory = directory
            urls = photos.indices.map { directory.appendingPathComponent("Photo \($0 + 1).jpg") }
            super.init()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for (photo, url) in zip(photos, urls) {
                    try photo.jpeg.write(to: url, options: .atomic)
                }
            } catch {
                Log.error(error, category: "photos")
            }
        }

        @objc func close() { dismiss() }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { urls.count }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            urls[index] as NSURL
        }

        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}

struct PlanCameraPicker: UIViewControllerRepresentable {
    let completion: (UIImage?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UINavigationControllerDelegate, UIImagePickerControllerDelegate {
        let completion: (UIImage?) -> Void
        init(completion: @escaping (UIImage?) -> Void) { self.completion = completion }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { completion(nil) }
        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            completion(info[.originalImage] as? UIImage)
        }
    }
}
