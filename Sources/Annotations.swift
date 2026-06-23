import SwiftUI
import UIKit
import Photos
import AVKit

// MARK: - Models

/// A user-created label, e.g. "Interesting" / "Café", with a colour.
struct Tag: Identifiable, Hashable {
    let id: Int
    var name: String
    var colorHex: String
    var color: Color { Color(hex: colorHex) }
    var uiColor: UIColor { UIColor(hex: colorHex) }
}

/// A reference to a photo/video that lives in the phone's Photos library.
/// We store ONLY the library identifier — never a copy of the media.
struct MediaItem: Identifiable, Hashable {
    let id: Int
    let assetID: String        // PHAsset.localIdentifier
    let type: String           // "photo" | "video"
    let createdAt: Double
    var isVideo: Bool { type == "video" }
}

/// A hex paired with the colour it should be drawn in.
struct HexFill {
    let hex: Hex
    let color: UIColor
}

/// Lets a tapped hex drive a `.sheet(item:)`.
extension Hex: Identifiable {
    var id: String { "\(q),\(r)" }
}

/// Preset colours offered when creating a tag.
enum TagPalette {
    static let colors = ["#FF3B30", "#FF9500", "#FFCC00", "#34C759", "#30B0C7",
                         "#007AFF", "#5856D6", "#AF52DE", "#FF2D55", "#8E8E93"]
}

// MARK: - Photos library

/// Saves captured media straight into the normal phone gallery (Recents — no
/// special album, no app-side copy) and records only its identifier against a
/// hex. Also loads thumbnails / full media back by identifier for display.
enum PhotoLibrary {
    static func ensureAccess() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .authorized || status == .limited { return true }
        let granted = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        return granted == .authorized || granted == .limited
    }

    static func saveImage(_ image: UIImage, toHex hex: Hex) {
        Task {
            guard await ensureAccess() else { return }
            var localID: String?
            try? await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetChangeRequest.creationRequestForAsset(from: image)
                localID = request.placeholderForCreatedAsset?.localIdentifier
            }
            if let id = localID {
                await MainActor.run { Database.shared.addMedia(forHex: hex, assetID: id, type: "photo") }
            }
        }
    }

    static func saveVideo(at fileURL: URL, toHex hex: Hex) {
        Task {
            guard await ensureAccess() else { return }
            var localID: String?
            try? await PHPhotoLibrary.shared().performChanges {
                if let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL) {
                    localID = request.placeholderForCreatedAsset?.localIdentifier
                }
            }
            if let id = localID {
                await MainActor.run { Database.shared.addMedia(forHex: hex, assetID: id, type: "video") }
            }
        }
    }

    private static func asset(_ id: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    static func thumbnail(for item: MediaItem, size: CGSize) async -> UIImage? {
        guard let asset = asset(item.assetID) else { return nil }
        return await image(from: asset, targetSize: size, mode: .aspectFill)
    }

    static func fullImage(for item: MediaItem) async -> UIImage? {
        guard let asset = asset(item.assetID) else { return nil }
        return await image(from: asset, targetSize: PHImageManagerMaximumSize, mode: .aspectFit)
    }

    static func player(for item: MediaItem) async -> AVPlayer? {
        guard let asset = asset(item.assetID) else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .automatic
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { playerItem, _ in
                continuation.resume(returning: playerItem.map { AVPlayer(playerItem: $0) })
            }
        }
    }

    private static func image(from asset: PHAsset, targetSize: CGSize,
                              mode: PHImageContentMode) async -> UIImage? {
        await withCheckedContinuation { continuation in
            var resumed = false
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat   // single callback
            options.isNetworkAccessAllowed = true
            options.resizeMode = .fast
            PHImageManager.default().requestImage(for: asset, targetSize: targetSize,
                                                  contentMode: mode, options: options) { img, _ in
                if !resumed { resumed = true; continuation.resume(returning: img) }
            }
        }
    }
}

// MARK: - Store

/// Holds tags, hex→tag assignments, the active filter and the frontier toggle.
@MainActor
final class AnnotationStore: ObservableObject {
    @Published var tags: [Tag] = []
    @Published var hexTags: [Hex: Set<Int>] = [:]
    @Published var mediaHexes: Set<Hex> = []
    @Published var filterTagID: Int? = nil { didSet { version += 1 } }
    @Published var showFrontier = false { didSet { version += 1 } }
    @Published var version = 0                  // bump to force the map to redraw

    private let db = Database.shared

    init() { reload() }

    func reload() {
        tags = db.tags()
        hexTags = db.allHexTags()
        mediaHexes = db.hexesWithMedia()
        version += 1
    }

    func tag(_ id: Int) -> Tag? { tags.first { $0.id == id } }

    @discardableResult
    func addTag(name: String, colorHex: String) -> Tag? {
        let t = db.addTag(name: name, colorHex: colorHex)
        reload()
        return t
    }

    func deleteTag(_ id: Int) {
        if filterTagID == id { filterTagID = nil }
        db.deleteTag(id)
        reload()
    }

    func toggle(hex: Hex, tagID: Int) {
        var set = hexTags[hex] ?? []
        let turnOn = !set.contains(tagID)
        if turnOn { set.insert(tagID) } else { set.remove(tagID) }
        hexTags[hex] = set.isEmpty ? nil : set
        db.setHexTag(hex, tagID: tagID, on: turnOn)
        version += 1
    }

    /// The tag whose colour a hex draws in (lowest id wins when several apply).
    func primaryTag(for hex: Hex) -> Tag? {
        guard let id = hexTags[hex]?.sorted().first else { return nil }
        return tag(id)
    }

    /// Resolves which hexes to draw and in what colour, honouring the filter.
    func fills(visited: Set<Hex>, defaultColor: UIColor) -> [HexFill] {
        if let fid = filterTagID {
            let color = tag(fid)?.uiColor ?? defaultColor
            return hexTags.compactMap { hex, ids in
                ids.contains(fid) ? HexFill(hex: hex, color: color) : nil
            }
        }
        return visited.map { HexFill(hex: $0, color: primaryTag(for: $0)?.uiColor ?? defaultColor) }
    }
}

// MARK: - Colour <-> hex string

extension UIColor {
    convenience init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("#") { s.removeFirst() }
        var value: UInt64 = 0
        Scanner(string: s).scanHexInt64(&value)
        let r = CGFloat((value & 0xFF0000) >> 16) / 255
        let g = CGFloat((value & 0x00FF00) >> 8) / 255
        let b = CGFloat(value & 0x0000FF) / 255
        self.init(red: r, green: g, blue: b, alpha: 1)
    }
}

extension Color {
    init(hex: String) { self.init(UIColor(hex: hex)) }
}
