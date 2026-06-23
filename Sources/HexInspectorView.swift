import SwiftUI
import UIKit
import AVKit

/// Opens when you tap a hex: assign tags, write a note, and view/add photos & videos.
struct HexInspectorView: View {
    let hex: Hex
    @ObservedObject var store: AnnotationStore
    @Environment(\.dismiss) private var dismiss

    @State private var note = ""
    @State private var media: [MediaItem] = []
    @State private var showCamera = false
    @State private var preview: MediaItem?
    @State private var showNewTag = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Tags") {
                    if store.tags.isEmpty {
                        Text("No tags yet — create one below.").foregroundStyle(.secondary)
                    }
                    ForEach(store.tags) { tag in
                        Button { store.toggle(hex: hex, tagID: tag.id) } label: {
                            HStack {
                                Circle().fill(tag.color).frame(width: 14, height: 14)
                                Text(tag.name).foregroundStyle(.primary)
                                Spacer()
                                if isOn(tag) { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                    }
                    Button { showNewTag = true } label: {
                        Label("New Tag", systemImage: "plus.circle")
                    }
                }

                Section("Note") {
                    TextField("Add a note…", text: $note, axis: .vertical)
                        .lineLimit(1...5)
                        .onChange(of: note) { _, value in
                            Database.shared.setNote(value, forHex: hex)
                        }
                }

                Section("Photos & Videos") {
                    if !media.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(media) { item in
                                    Button { preview = item } label: {
                                        ThumbnailView(item: item)
                                            .frame(width: 84, height: 84)
                                            .clipShape(RoundedRectangle(cornerRadius: 10))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    Button { showCamera = true } label: {
                        Label("Take Photo / Video", systemImage: "camera")
                    }
                    Text("Saved to your Photos; the map keeps only a link.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("This Hex")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
        .onAppear(perform: load)
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker(hex: hex) { reloadMedia() }.ignoresSafeArea()
        }
        .sheet(item: $preview) { MediaPreview(item: $0) }
        .sheet(isPresented: $showNewTag) { NewTagView(store: store) }
    }

    private func isOn(_ tag: Tag) -> Bool { store.hexTags[hex]?.contains(tag.id) ?? false }

    private func load() {
        note = Database.shared.note(forHex: hex)
        media = Database.shared.media(forHex: hex)
    }
    private func reloadMedia() {
        // Saving to Photos is async; refresh shortly after the camera closes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            media = Database.shared.media(forHex: hex)
            store.reload()
        }
    }
}

/// Create a new tag (name + colour from a preset palette).
struct NewTagView: View {
    @ObservedObject var store: AnnotationStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var colorHex = TagPalette.colors.first!

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Name") { TextField("e.g. Interesting", text: $name) }
                Section("Colour") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 12) {
                        ForEach(TagPalette.colors, id: \.self) { hex in
                            Circle().fill(Color(hex: hex)).frame(height: 38)
                                .overlay {
                                    if hex == colorHex {
                                        Image(systemName: "checkmark").bold().foregroundStyle(.white)
                                    }
                                }
                                .onTapGesture { colorHex = hex }
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("New Tag")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Add") { store.addTag(name: trimmed, colorHex: colorHex); dismiss() }
                        .disabled(trimmed.isEmpty)
                }
            }
        }
    }
}

/// Manage all tags (add / delete). Deleting a tag also unassigns it everywhere.
struct TagsManagerView: View {
    @ObservedObject var store: AnnotationStore
    @Environment(\.dismiss) private var dismiss
    @State private var showNew = false

    var body: some View {
        NavigationStack {
            List {
                if store.tags.isEmpty {
                    Text("No tags yet. Tap ＋ to create one.").foregroundStyle(.secondary)
                }
                ForEach(store.tags) { tag in
                    HStack {
                        Circle().fill(tag.color).frame(width: 16, height: 16)
                        Text(tag.name)
                    }
                }
                .onDelete { indexes in
                    indexes.map { store.tags[$0].id }.forEach(store.deleteTag)
                }
            }
            .navigationTitle("Tags")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showNew = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $showNew) { NewTagView(store: store) }
        }
    }
}

/// Thumbnail tile for a photo/video (loaded from Photos by reference).
struct ThumbnailView: View {
    let item: MediaItem
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Rectangle().fill(.gray.opacity(0.2))
                ProgressView()
            }
            if item.isVideo {
                Image(systemName: "play.circle.fill")
                    .font(.title2).foregroundStyle(.white).shadow(radius: 2)
            }
        }
        .task { image = await PhotoLibrary.thumbnail(for: item, size: CGSize(width: 200, height: 200)) }
    }
}

/// Full-screen viewer for a photo or video, loaded from Photos by reference.
struct MediaPreview: View {
    let item: MediaItem
    @State private var image: UIImage?
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if item.isVideo {
                if let player {
                    VideoPlayer(player: player).ignoresSafeArea().onAppear { player.play() }
                } else { ProgressView().tint(.white) }
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
        }
        .task {
            if item.isVideo { player = await PhotoLibrary.player(for: item) }
            else { image = await PhotoLibrary.fullImage(for: item) }
        }
    }
}

/// Opens the camera for photo OR video; saves to the phone gallery and links it to the hex.
struct CameraPicker: UIViewControllerRepresentable {
    let hex: Hex
    let onDone: () -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = ["public.image", "public.movie"]
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(hex: hex, onDone: onDone) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let hex: Hex
        let onDone: () -> Void
        init(hex: Hex, onDone: @escaping () -> Void) { self.hex = hex; self.onDone = onDone }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let url = info[.mediaURL] as? URL {
                PhotoLibrary.saveVideo(at: url, toHex: hex)
            } else if let image = info[.originalImage] as? UIImage {
                PhotoLibrary.saveImage(image, toHex: hex)
            }
            picker.dismiss(animated: true) { self.onDone() }
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            picker.dismiss(animated: true) { self.onDone() }
        }
    }
}
