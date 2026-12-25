import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Link WhatsApp / Signal as a linked device by scanning a QR code with your phone.
struct LinkSheet: View {
    @Environment(AppModel.self) private var model
    let network: String
    @Binding var isPresented: Bool
    @State private var work = false
    @State private var started = false
    @State private var tgConfigured = true
    @State private var changingKey = false
    @State private var apiID = ""
    @State private var apiHash = ""
    @State private var password = ""
    @State private var setupError = ""

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                NetworkBadge(network: network, size: 26)
                Text("Link \(Networks.name(network))").font(.title3.weight(.semibold))
                Spacer()
            }
            if network == "telegram" && (!tgConfigured || changingKey) {
                Text("Telegram needs your own free developer key: open my.telegram.org → API development tools (App title: Frequency, Platform: Desktop), then paste api_id and api_hash here.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                TextField("api_id (a number)", text: $apiID)
                SecureField("api_hash (32 characters)", text: $apiHash)
                if !setupError.isEmpty { Text(setupError).font(.caption).foregroundStyle(.red) }
                HStack {
                    Spacer()
                    Button("Cancel") { isPresented = false }
                    Button("Save") { saveTelegram() }.buttonStyle(.borderedProminent).disabled(apiID.isEmpty || apiHash.isEmpty)
                }
            } else if model.linkPasswordNeeded[network] == true {
                Text("This account has a two-step password. Enter it to finish signing in.").font(.callout)
                SecureField("Telegram password", text: $password).onSubmit { sendPassword() }
                HStack { Spacer(); Button("Continue") { sendPassword() }.buttonStyle(.borderedProminent).disabled(password.isEmpty) }
            } else if !started {
                Text(intro).font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Toggle("This is a Work account", isOn: $work).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    if network == "telegram" { Button("Change Key…") { changeKey() } }
                    Spacer()
                    Button("Cancel") { isPresented = false }
                    Button("Show QR Code") { start() }.buttonStyle(.borderedProminent)
                }
            } else if let done = model.linkDone[network] {
                Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.title3)
                    .task { try? await Task.sleep(for: .seconds(1.5)); isPresented = false }
            } else if let err = model.linkError[network] {
                Text(err).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    // A mistyped api_id or api_hash only shows up here, when Telegram refuses it.
                    if network == "telegram" { Button("Change Key…") { changeKey() } }
                    Spacer()
                    Button("Close") { isPresented = false }
                    Button("Try Again") { start() }.buttonStyle(.borderedProminent)
                }
            } else {
                Group {
                    if let code = model.linkQR[network], let img = QR.image(code) {
                        Image(nsImage: img).interpolation(.none).resizable().frame(width: 240, height: 240)
                            .padding(12).background(.white, in: RoundedRectangle(cornerRadius: 12))
                    } else {
                        ProgressView().frame(width: 264, height: 264)
                    }
                }
                Text(steps).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                HStack { Spacer(); Button("Cancel") { cancel() } }
            }
        }
        .padding(22)
        .frame(width: 440)
        .task {
            if network == "telegram", let r = try? await model.core.call("telegram.getApp") as? [String: Any] {
                tgConfigured = r["configured"] as? Bool ?? false
            }
        }
    }

    private func changeKey() {
        setupError = ""
        started = false
        changingKey = true
    }

    private func saveTelegram() {
        Task {
            do {
                try await model.core.call("telegram.setApp", ["api_id": Int(apiID.trimmingCharacters(in: .whitespaces)) ?? 0, "api_hash": apiHash])
                apiHash = ""
                tgConfigured = true
                changingKey = false
            } catch { setupError = error.localizedDescription }
        }
    }

    private func sendPassword() {
        let pw = password
        password = ""
        model.linkPasswordNeeded[network] = false
        Task { try? await model.core.call("link.password", ["network": network, "password": pw]) }
    }

    private var intro: String {
        switch network {
        case "whatsapp": return "Frequency becomes a linked device, like WhatsApp Desktop. Your phone doesn't need to stay online. Your recent chats import after linking."
        case "signal": return "Frequency becomes a linked device, like Signal Desktop. Messages stay end-to-end encrypted until they reach this Mac."
        case "telegram": return "Frequency signs in as a desktop app through Telegram's official API. Your recent chats import after linking."
        default: return ""
        }
    }

    private var steps: String {
        switch network {
        case "whatsapp": return "On your phone: WhatsApp → Settings → Linked Devices → Link a Device, then point the camera at this code."
        case "signal": return "On your phone: Signal → Settings → Linked devices → Link new device (+), then scan this code."
        case "telegram": return "On your phone: Telegram → Settings → Devices → Link Desktop Device, then scan this code."
        default: return ""
        }
    }

    private func start() {
        started = true
        model.linkQR[network] = nil
        model.linkError[network] = nil
        model.linkDone[network] = nil
        Task {
            do { try await model.core.call("link.start", ["network": network, "space": work ? "work" : "personal"]) }
            catch { model.linkError[network] = error.localizedDescription }
        }
    }

    private func cancel() {
        Task { try? await model.core.call("link.cancel", ["network": network]) }
        isPresented = false
    }
}

enum QR {
    static func image(_ text: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: out.extent.width / 2, height: out.extent.height / 2))
    }
}
