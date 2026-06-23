import SwiftUI
import UIKit
import CoreLocation
import MessageUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var location = LocationManager()
    @StateObject private var store = AnnotationStore()

    @State private var showHistory = false
    @State private var showTags = false
    @State private var selectedHex: Hex?
    @State private var cameraHex: Hex?

    private static let defaultFill = UIColor.systemBlue

    private var fills: [HexFill] {
        store.fills(visited: location.visited, defaultColor: Self.defaultFill)
    }
    private var frontier: Set<Hex> {
        store.showFrontier ? HexGrid.frontier(of: location.visited) : []
    }

    var body: some View {
        ZStack(alignment: .top) {
            MapView(fills: fills,
                    frontier: frontier,
                    mediaHexes: store.mediaHexes,
                    followsUser: true,
                    styleVersion: store.version &+ location.visited.count,
                    onTapHex: { selectedHex = $0 })
                .ignoresSafeArea()

            topBar

            VStack { Spacer(); filterBar }
        }
        .onAppear { location.start() }
        .sheet(isPresented: $showHistory) { HistoryView(location: location, store: store) }
        .sheet(isPresented: $showTags) { TagsManagerView(store: store) }
        .sheet(item: $selectedHex) { HexInspectorView(hex: $0, store: store) }
        .fullScreenCover(item: $cameraHex) { hex in
            CameraPicker(hex: hex) { store.reload() }.ignoresSafeArea()
        }
    }

    // MARK: Top bar

    private var topBar: some View {
        HStack(alignment: .top) {
            statsBar
            Spacer()
            VStack(spacing: 10) {
                roundButton("clock.arrow.circlepath") { showHistory = true }
                roundButton("camera.fill") {
                    if let c = location.current { cameraHex = HexGrid.hex(for: c) }
                }
                .opacity(location.current == nil ? 0.4 : 1)
                .disabled(location.current == nil)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private func roundButton(_ system: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.headline)
                .frame(width: 44, height: 44)
                .background(.ultraThinMaterial, in: Circle())
        }
        .shadow(radius: 3, y: 1)
    }

    private var statsBar: some View {
        HStack(spacing: 16) {
            stat(value: "\(location.visited.count)", label: "tiles")
            Divider().frame(height: 28)
            stat(value: areaText, label: "explored")
            if !location.authorizedAlways {
                Image(systemName: "location.slash.fill").foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 3, y: 1)
    }

    private func stat(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).font(.headline.monospacedDigit())
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var areaText: String {
        let lat = location.current?.latitude ?? 40
        let km2 = Double(location.visited.count)
            * HexGrid.hexAreaSquareMeters(atLatitude: lat) / 1_000_000
        return String(format: km2 < 1 ? "%.2f km²" : "%.1f km²", km2)
    }

    // MARK: Filter bar

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(text: "All", color: .secondary, active: store.filterTagID == nil) {
                    store.filterTagID = nil
                }
                ForEach(store.tags) { tag in
                    chip(text: tag.name, color: tag.color, active: store.filterTagID == tag.id) {
                        store.filterTagID = (store.filterTagID == tag.id) ? nil : tag.id
                    }
                }
                Divider().frame(height: 22)
                iconChip("flag.checkered", active: store.showFrontier) {
                    store.showFrontier.toggle()
                }
                iconChip("tag", active: false) { showTags = true }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func chip(text: String, color: Color, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 9, height: 9)
                Text(text).font(.subheadline)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(active ? AnyShapeStyle(color.opacity(0.25)) : AnyShapeStyle(.clear),
                        in: Capsule())
            .overlay(Capsule().stroke(active ? color : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func iconChip(_ system: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: system)
                .font(.subheadline)
                .padding(.horizontal, 11).padding(.vertical, 7)
                .background(active ? AnyShapeStyle(Color.orange.opacity(0.25)) : AnyShapeStyle(.clear),
                            in: Capsule())
                .overlay(Capsule().stroke(active ? Color.orange : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - History

/// Lists every day that has recorded data. Tap a day to see its map.
/// Also hosts Export (email a backup) and Import (restore from a backup).
struct HistoryView: View {
    @ObservedObject var location: LocationManager
    @ObservedObject var store: AnnotationStore
    @Environment(\.dismiss) private var dismiss

    @State private var days: [DaySummary] = []
    @State private var exportURL: URL?
    @State private var showMail = false
    @State private var showShare = false
    @State private var showImporter = false
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if days.isEmpty {
                    ContentUnavailableView("No history yet",
                        systemImage: "map",
                        description: Text("Walk or drive with the app open to start recording."))
                } else {
                    List(days) { day in
                        NavigationLink(value: day) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(day.displayDate)
                                Text("\(day.pointCount) points")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("History")
            .navigationDestination(for: DaySummary.self) { DayMapView(day: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { exportData() } label: {
                            Label("Export / Email Backup", systemImage: "square.and.arrow.up")
                        }
                        Button { showImporter = true } label: {
                            Label("Import Backup", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { days = Database.shared.daysWithData() }
        .sheet(isPresented: $showMail) {
            if let url = exportURL {
                MailComposeView(
                    subject: "MyExplore backup",
                    body: "Attached is my MyExplore data backup. Keep this file — open the app, tap ••• → Import Backup to restore it.",
                    attachmentURL: url) { showMail = false }
            }
        }
        .sheet(isPresented: $showShare) {
            if let url = exportURL { ShareSheet(items: [url]) }
        }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.json],
                      allowsMultipleSelection: false) { result in
            handleImport(result)
        }
        .alert("MyExplore", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private func exportData() {
        guard let data = Database.shared.exportData() else {
            alertMessage = "Nothing to export yet."
            return
        }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd"
        let name = "MyExplore-Backup-\(stamp.string(from: Date())).json"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            exportURL = url
            if MFMailComposeViewController.canSendMail() { showMail = true } else { showShare = true }
        } catch {
            alertMessage = "Could not create the backup file."
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                alertMessage = "Could not read that file."; return
            }
            guard let r = Database.shared.importData(from: data) else {
                alertMessage = "That doesn't look like a MyExplore backup."; return
            }
            location.reloadVisited()
            store.reload()
            days = Database.shared.daysWithData()
            alertMessage = "Imported \(r.hexes) tiles, \(r.points) points, \(r.tags) tags, \(r.media) photos/videos."
        case .failure(let error):
            alertMessage = "Import failed: \(error.localizedDescription)"
        }
    }
}

/// Shows one day's route (orange line) and the hexagons explored that day.
struct DayMapView: View {
    let day: DaySummary
    @State private var path: [CLLocationCoordinate2D] = []
    @State private var hexes: Set<Hex> = []

    var body: some View {
        MapView(fills: hexes.map { HexFill(hex: $0, color: .systemBlue) },
                path: path, followsUser: false, fitToContent: true)
            .ignoresSafeArea(edges: .bottom)
            .navigationTitle(day.displayDate)
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .bottom) {
                Text("\(hexes.count) tiles · \(path.count) points")
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 12)
            }
            .onAppear {
                let p = Database.shared.trackPath(onDay: day.day)
                path = p
                hexes = Set(p.map { HexGrid.hex(for: $0) })
            }
    }
}

// MARK: - Email & Share wrappers

/// Presents the system Mail composer with the backup file already attached.
struct MailComposeView: UIViewControllerRepresentable {
    let subject: String
    let body: String
    let attachmentURL: URL
    let onFinish: () -> Void

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        if let data = try? Data(contentsOf: attachmentURL) {
            vc.addAttachmentData(data, mimeType: "application/json",
                                 fileName: attachmentURL.lastPathComponent)
        }
        return vc
    }
    func updateUIViewController(_ vc: MFMailComposeViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
        func mailComposeController(_ controller: MFMailComposeViewController,
                                   didFinishWith result: MFMailComposeResult, error: Error?) {
            onFinish()
        }
    }
}

/// Standard iOS share sheet (used when Mail isn't configured).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
