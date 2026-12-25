import ImageIO
import SwiftUI

// Fanvue vault picker, media shared in a chat, and fan stats. Everything here loads on demand and is
// dropped when you close it: thumbnails are small (≤ 240 px), cached only while the picker or chat
// is on screen, and Fanvue's links are signed and expire, so nothing is stored.

/// Small, downscaled pictures from Fanvue links. Cleared when the vault closes / you leave the chat.
@MainActor
final class RemoteThumbs {
    static let shared = RemoteThumbs()
    private let cache = NSCache<NSString, NSImage>()
    private init() { cache.countLimit = 80; cache.totalCostLimit = 20 * 1024 * 1024 }

    func image(_ url: String) -> NSImage? { cache.object(forKey: url as NSString) }

    func load(_ url: String, maxPixel: Int = 240) async -> NSImage? {
        if let i = image(url) { return i }
        guard let u = URL(string: url) else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(from: u), (resp as? HTTPURLResponse)?.statusCode ?? 200 < 400 else {
            failures += 1
            if failures <= 3 { AppLog.write("fanvue picture failed to download (\(u.host ?? "?"))") }
            return nil
        }
        let img: NSImage? = await Task.detached(priority: .utility) {
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                                                       kCGImageSourceThumbnailMaxPixelSize: maxPixel] as CFDictionary)
            else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }.value
        if let img { cache.setObject(img, forKey: url as NSString, cost: Int(img.size.width * img.size.height * 4)) }
        return img
    }

    func clear() { cache.removeAllObjects(); failures = 0 }
    private var failures = 0
}

struct RemoteThumb: View {
    let url: String
    var size: CGFloat
    var video = false
    var locked = false
    @State private var img: NSImage?
    var body: some View {
        ZStack {
            if let img { Image(nsImage: img).resizable().aspectRatio(contentMode: .fill) }
            else { Rectangle().fill(.quaternary).overlay(Image(systemName: video ? "video" : "photo").foregroundStyle(.tertiary)) }
            if video { Image(systemName: "play.fill").font(.app(size * 0.22)).foregroundStyle(.white).shadow(radius: 2) }
            if locked {
                Image(systemName: "lock.fill").font(.app(max(9, size * 0.16))).foregroundStyle(.white).padding(3)
                    .background(.black.opacity(0.55), in: Circle()).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing).padding(3)
            }
        }
        .snooped(size > 60 ? 14 : 9)
        .frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) { img = RemoteThumbs.shared.image(url); if img == nil, !url.isEmpty { img = await RemoteThumbs.shared.load(url) } }
    }
}

// MARK: - Vault picker

struct VaultItem: Identifiable, Hashable {
    let id: String
    let type: String
    let name: String
    let thumb: String
    let lengthMs: Int
    let price: Double?
}

struct VaultPicker: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let chat: ChatRow
    @Binding var text: String
    @State private var items: [VaultItem] = []
    @State private var next = ""
    @State private var loading = false
    @State private var error: String?
    @State private var type = ""
    @State private var folders: [String] = []
    @State private var folder = ""
    @State private var search = ""
    @State private var selected: [String] = []
    @State private var lock = false
    @State private var price = "10"
    @State private var previewFirst = false
    @State private var sending = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Vault").font(.app(15, weight: .semibold))
                Picker("", selection: $type) {
                    Text("All").tag(""); Text("Photos").tag("image"); Text("Videos").tag("video"); Text("Audio").tag("audio")
                }.pickerStyle(.segmented).frame(width: 280)
                TextField("Search by name", text: $search).textFieldStyle(.roundedBorder).onSubmit { reload() }
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, folders.isEmpty ? 12 : 6)
            if !folders.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach([""] + folders, id: \.self) { f in
                            Button { folder = f } label: {
                                Label(f.isEmpty ? "All media" : f, systemImage: f.isEmpty ? "square.grid.2x2" : "folder")
                                    .font(.app(12, weight: folder == f ? .semibold : .regular))
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .background(folder == f ? Color.accentColor.opacity(0.2) : Color.primary.opacity(0.06), in: Capsule())
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 12)
                }
                .padding(.bottom, 8)
            }
            Divider()
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 8)], spacing: 8) {
                    ForEach(items) { it in
                        let n = selected.firstIndex(of: it.id)
                        ZStack(alignment: .topLeading) {
                            RemoteThumb(url: it.thumb, size: 112, video: it.type == "video")
                            if let n {
                                Text("\(n + 1)").font(.app(11, weight: .bold)).foregroundStyle(.white)
                                    .frame(width: 22, height: 22).background(Color.accentColor, in: Circle()).padding(5)
                            }
                            if it.lengthMs > 0 {
                                Text(Self.dur(it.lengthMs)).font(.app(10, weight: .semibold)).foregroundStyle(.white)
                                    .padding(.horizontal, 4).padding(.vertical, 1).background(.black.opacity(0.6), in: Capsule())
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(4)
                            }
                        }
                        .frame(width: 112, height: 112)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(n != nil ? Color.accentColor : .clear, lineWidth: 3))
                        .contentShape(Rectangle())
                        .onTapGesture { if let n { selected.remove(at: n) } else { selected.append(it.id) } }
                        .help(it.name)
                        .onAppear { if it.id == items.last?.id { more() } }
                    }
                }
                .padding(12)
                if loading { ProgressView().padding() }
                if let error { Text(error).font(.callout).foregroundStyle(.orange).padding() }
                if !loading && items.isEmpty && error == nil { Text("Nothing in your vault matches.").foregroundStyle(.secondary).padding() }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                TextField("Message (optional)", text: $text, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
                HStack(spacing: 10) {
                    Toggle("Lock with a price", isOn: $lock)
                    if lock {
                        HStack(spacing: 2) { Text("$"); TextField("10", text: $price).frame(width: 60).textFieldStyle(.roundedBorder) }
                        if selected.count > 1 { Toggle("First one free as a preview", isOn: $previewFirst) }
                    }
                    Spacer()
                    Text(selected.isEmpty ? "Pick photos or videos" : "\(selected.count) selected").font(.callout).foregroundStyle(.secondary)
                    Button(sending ? "Sending…" : "Send") { send() }
                        .buttonStyle(.borderedProminent).disabled(selected.isEmpty || sending || (lock && cents == nil))
                        .keyboardShortcut(.return, modifiers: .command)
                }
                if lock, cents == nil { Text("Price must be at least $3.").font(.caption).foregroundStyle(.orange) }
            }
            .padding(12)
        }
        .frame(width: 720, height: 600)
        .task {
            reload()
            if let r = try? await model.core.call("fanvue.folders", ["chat_id": chat.id]) as? [String: Any] { folders = r["folders"] as? [String] ?? [] }
        }
        .onChange(of: type) { _, _ in reload() }
        .onChange(of: folder) { _, _ in reload() }
        .onDisappear { RemoteThumbs.shared.clear() } // closing the vault lets every picture go
    }

    private var cents: Int? {
        guard let d = Double(price.replacingOccurrences(of: ",", with: ".")), d >= 3 else { return nil }
        return Int((d * 100).rounded())
    }

    static func dur(_ ms: Int) -> String { let s = ms / 1000; return String(format: "%d:%02d", s / 60, s % 60) }

    private func reload() { items = []; next = ""; fetch() }
    private func more() { if !next.isEmpty && !loading { fetch() } }

    private func fetch() {
        loading = true; error = nil
        let cursor = next
        Task {
            defer { loading = false }
            do {
                let r = try await model.core.call("fanvue.vault", ["chat_id": chat.id, "cursor": cursor, "type": type, "name": search, "folder": folder]) as? [String: Any]
                let list = (r?["items"] as? [[String: Any]] ?? []).map {
                    VaultItem(id: $0["uuid"] as? String ?? "", type: $0["type"] as? String ?? "", name: $0["name"] as? String ?? "",
                              thumb: $0["thumb"] as? String ?? "", lengthMs: ($0["length_ms"] as? NSNumber)?.intValue ?? 0,
                              price: ($0["recommended_price"] as? NSNumber)?.doubleValue)
                }
                items += list.filter { n in !items.contains { $0.id == n.id } }
                next = r?["next"] as? String ?? ""
            } catch { self.error = error.localizedDescription }
        }
    }

    private func send() {
        sending = true; error = nil
        var p: [String: Any] = ["chat_id": chat.id, "text": text, "media": selected]
        if lock, let c = cents {
            p["price_cents"] = c
            if previewFirst, let first = selected.first { p["preview"] = first }
        }
        Task {
            defer { sending = false }
            do {
                _ = try await model.core.call("fanvue.sendMedia", p)
                text = ""
                model.notice = lock ? "Sent \(selected.count) locked for $\(price) ✓" : "Sent \(selected.count) from your vault ✓"
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - Chat header: fan stats and shared media

struct FanvueChatInfo: View {
    @Environment(AppModel.self) private var model
    let chat: ChatRow
    @State private var stats: [String: Any] = [:]
    @State private var media: [[String: Any]] = []
    @State private var who = 0 // 0 all, 1 them, 2 me
    @State private var viewing: String?
    @State private var error: String?
    @State private var fan: FanvueFanInfo?

    var body: some View {
        HStack(spacing: 10) {
            statsView
            FanvueFanButton(chat: chat, info: $fan)
            Spacer(minLength: 6)
            if !media.isEmpty {
                Picker("", selection: $who) { Text("All").tag(0); Text("Them").tag(1); Text("Me").tag(2) }
                    .pickerStyle(.segmented).frame(width: 140).controlSize(.small)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(shown.prefix(20).enumerated()), id: \.offset) { _, m in
                            let video = (m["type"] as? String) == "video"
                            let locked = (m["price_cents"] as? NSNumber)?.intValue ?? 0 > 0 && !((m["purchased"] as? Bool) ?? false)
                            RemoteThumb(url: m["thumb"] as? String ?? "", size: 34, video: video, locked: locked)
                                .onTapGesture { open(m) }
                                .help(help(m))
                        }
                    }
                }
                .frame(maxWidth: 360)
            }
        }
        .task(id: chat.id) { await load() }
        .onDisappear { RemoteThumbs.shared.clear() }
        .sheet(item: Binding(get: { viewing.map(URLBox.init) }, set: { viewing = $0?.url })) { b in
            BigImage(url: b.url).snooped(20, keepsState: true)
        }
    }

    private var shown: [[String: Any]] {
        media.filter { who == 0 || (who == 2) == (($0["from_me"] as? Bool) ?? false) }
    }

    @ViewBuilder private var statsView: some View {
        if let status = stats["status"] as? String {
            HStack(spacing: 6) {
                Text(label(status)).font(.app(10, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(status == "subscriber" ? Color.green : status == "expired" ? .orange : .gray, in: Capsule())
                Text(money(stats["spent_cents"]) + " spent").font(.app(11, weight: .semibold))
                if let t = (stats["tips_cents"] as? NSNumber)?.intValue, t > 0 { Text("· tips " + money(t)).font(.app(11)).foregroundStyle(.secondary) }
                if let last = date(stats["last_purchase"]) { Text("· last buy " + last.formatted(.relative(presentation: .named))).font(.app(11)).foregroundStyle(.secondary) }
                if let r = date(stats["renews_at"]), status == "subscriber" {
                    Text("· \((stats["auto_renew"] as? Bool) == true ? "renews" : "ends") " + r.formatted(date: .abbreviated, time: .omitted)).font(.app(11)).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        } else if let error {
            Text(error).font(.app(11)).foregroundStyle(.secondary).lineLimit(1).help(error)
        }
    }

    private func load() async {
        stats = [:]; media = []; error = nil; fan = nil
        async let s = try? model.core.call("fanvue.fanStats", ["chat_id": chat.id]) as? [String: Any]
        async let m = try? model.core.call("fanvue.chatMedia", ["chat_id": chat.id, "limit": 30]) as? [String: Any]
        async let i = Self.fanInfo(model, chat.id)
        let (st, md, fi) = await (s, m, i)
        stats = st ?? [:]
        media = md?["items"] as? [[String: Any]] ?? []
        fan = fi
        if st == nil { error = "Fan stats unavailable (Fanvue signed out?)" }
    }

    /// Online / nickname / mute / notes. A failure still gives a panel that says why (in its notes line).
    private static func fanInfo(_ model: AppModel, _ chatID: Int64) async -> FanvueFanInfo {
        do {
            let r = try await model.core.call("fanvue.fanInfo", ["chat_id": chatID]) as? [String: Any]
            return FanvueFanInfo(r ?? [:])
        } catch {
            AppLog.write("fanvue: fan details failed: \(error.localizedDescription)")
            var f = FanvueFanInfo()
            f.notesError = error.localizedDescription
            return f
        }
    }

    private func open(_ m: [String: Any]) {
        guard let main = m["main"] as? String, let url = URL(string: main) else { return }
        if (m["type"] as? String) == "video" { model.playingVideo = url } else { viewing = main }
    }

    private func help(_ m: [String: Any]) -> String {
        let from = (m["from_me"] as? Bool) == true ? "You sent" : "They sent"
        let p = (m["price_cents"] as? NSNumber)?.intValue ?? 0
        return from + (p > 0 ? " · \(money(p))" + ((m["purchased"] as? Bool) == true ? " · bought" : " · not bought") : "")
    }

    private func label(_ s: String) -> String {
        switch s { case "subscriber": "Subscriber"; case "expired": "Expired"; case "follower": "Follower"; default: "Not contactable" }
    }
    private func money(_ v: Any?) -> String {
        let c = (v as? NSNumber)?.intValue ?? (v as? Int) ?? 0
        return c % 100 == 0 ? "$\(c / 100)" : String(format: "$%.2f", Double(c) / 100)
    }
    private func date(_ v: Any?) -> Date? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
    }
}

struct URLBox: Identifiable { let url: String; var id: String { url } }

struct BigImage: View {
    let url: String
    @Environment(\.dismiss) private var dismiss
    @State private var img: NSImage?
    var body: some View {
        ZStack {
            Color.black
            if let img { Image(nsImage: img).resizable().aspectRatio(contentMode: .fit) } else { ProgressView().tint(.white) }
        }
        .frame(minWidth: 500, idealWidth: 800, minHeight: 400, idealHeight: 700)
        .onTapGesture { dismiss() }
        .task { img = await RemoteThumbs.shared.load(url, maxPixel: 1800) }
        .onDisappear { img = nil }
    }
}
