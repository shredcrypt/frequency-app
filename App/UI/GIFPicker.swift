import AppKit
import SwiftUI

/// GIF search (Tenor or GIPHY, your key). Previews only exist while this popover is open.
/// Clicking a GIF puts it in the message box like any file: add a caption, then Enter sends it.
struct GIFPicker: View {
    @Environment(AppModel.self) private var model
    let chatID: Int64
    @Binding var isPresented: Bool
    /// Called once the GIF is in the message box (puts the cursor back in the box).
    var onPicked: () -> Void = {}
    @State private var query = ""
    @State private var results: [GIFResult] = []
    @State private var hasKey: Bool?
    @State private var error = ""
    @State private var searching = false
    /// The GIF being fetched into the message box.
    @State private var picking: String?
    /// Each search gets a number; only the newest one may fill the grid (an older, slower reply is dropped).
    @State private var searchNumber = 0

    var body: some View {
        VStack(spacing: 8) {
            if hasKey == false {
                Text("GIF search needs a free Tenor or GIPHY key. Add it in Settings → Chat.").font(.app(12)).padding()
                Button("Open Settings") { SettingsWindow.show() }
            } else {
                TextField("Search GIFs", text: $query).textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await search() } }
                    .onChange(of: query) { _, q in
                        Task { try? await Task.sleep(for: .milliseconds(350)); if q == query { await search() } }
                    }
                if !error.isEmpty {
                    Text(error).font(.app(11)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 6)], spacing: 6) {
                        // Keyed by the GIF itself, never its position, so the picture shown is always the one you get.
                        ForEach(results) { r in
                            RemoteGIF(url: r.preview)
                                .frame(height: 90).clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay {
                                    if picking == r.id {
                                        RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.35))
                                            .overlay(ProgressView().controlSize(.small))
                                    }
                                }
                                .contentShape(Rectangle())
                                .onTapGesture { pick(r) }
                                .opacity(picking != nil && picking != r.id ? 0.5 : 1)
                        }
                    }
                }
                .overlay {
                    if results.isEmpty && !searching && error.isEmpty && hasKey == true {
                        Text(query.isEmpty ? "Nothing to show yet." : "No GIFs found for “\(query)”.")
                            .font(.app(12)).foregroundStyle(.secondary)
                    }
                }
                Text(picking != nil ? "Adding…" : searching ? "Searching…" : "Click a GIF, add a caption if you like, then press Enter")
                    .font(.app(10)).foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(width: 380, height: 420)
        .task {
            hasKey = (try? await model.core.call("gif.hasKey")) as? Bool ?? false
            if hasKey == true { await search() }
        }
    }

    private func search() async {
        searchNumber += 1
        let mine = searchNumber, q = query
        searching = true
        do {
            let raw = (try await model.core.call("gif.search", ["query": q]) as? [[String: Any]]) ?? []
            guard mine == searchNumber else { return }
            results = GIFResult.list(raw)
            error = ""
            AppLog.write("gif: search found \(results.count) (query \(q.isEmpty ? "empty" : "typed"))")
        } catch {
            guard mine == searchNumber else { return }
            self.error = "Couldn't search GIFs: \(error.localizedDescription)"
            AppLog.write("gif: search failed: \(error.localizedDescription)")
        }
        searching = false
    }

    private func pick(_ r: GIFResult) {
        guard picking == nil else { return }
        picking = r.id
        error = ""
        Task {
            defer { picking = nil }
            do {
                let reply = try await model.core.call("gif.download", ["chat_id": chatID, "gif": r.raw]) as? [String: Any]
                guard let path = reply?["path"] as? String, !path.isEmpty else {
                    error = "Couldn't add this GIF: no file came back. Pick another one."
                    AppLog.write("gif: download gave no file for id=\(r.id)")
                    return
                }
                model.addPending([URL(fileURLWithPath: path)], chat: chatID)
                AppLog.write("gif: added id=\(r.id) to the message box")
                isPresented = false
                onPicked()
            } catch {
                self.error = "Couldn't add this GIF: \(error.localizedDescription)"
                AppLog.write("gif: download failed for id=\(r.id): \(error.localizedDescription)")
            }
        }
    }
}

/// One search result. `raw` goes back to the engine unchanged when it is picked.
struct GIFResult: Identifiable {
    let id: String
    let preview: String
    let raw: [String: Any]

    /// Drops results with no id or no picture, and repeats (the grid needs each id once).
    static func list(_ raw: [[String: Any]]) -> [GIFResult] {
        var seen = Set<String>()
        return raw.compactMap { r in
            guard let id = r["id"] as? String, !id.isEmpty, let preview = r["preview"] as? String, !preview.isEmpty,
                  seen.insert(id).inserted else { return nil }
            return GIFResult(id: id, preview: preview, raw: r)
        }
    }
}

/// A small animated preview from the web. Loads again whenever its address changes, and says when it couldn't load.
struct RemoteGIF: View {
    let url: String
    @State private var image: NSImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let image { AnimatedNSImage(image: image) }
            else if failed { Text("Couldn't load").font(.app(10)).foregroundStyle(.secondary) }
        }
        .task(id: url) {
            image = nil; failed = false
            guard let u = URL(string: url) else { failed = true; return }
            do {
                let (data, _) = try await URLSession.shared.data(from: u)
                if Task.isCancelled { return }
                if let img = NSImage(data: data) { image = img } else {
                    failed = true
                    AppLog.write("gif: a preview wasn't a picture")
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                failed = true
                AppLog.write("gif: a preview couldn't load: \(error.localizedDescription)")
            }
        }
    }
}

private struct AnimatedNSImage: NSViewRepresentable {
    let image: NSImage
    func makeNSView(context: Context) -> NSImageView {
        let v = NSImageView()
        v.animates = true
        v.imageScaling = .scaleProportionallyUpOrDown
        v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        v.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        v.image = image
        return v
    }
    func updateNSView(_ v: NSImageView, context: Context) {
        if v.image !== image { v.image = image }
    }
}
