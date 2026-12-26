import SwiftUI

/// A small list anchored to the email or password field the person just clicked.
/// Choosing one fills both boxes. The last row hands the box to Apple's Passwords AutoFill
/// instead (`SystemAutoFill`), so the two lists never show at the same time.
///
/// Only the list itself takes a click. A click anywhere else on the page reaches the page.
/// The list used to cover the page and then ignore the click, so it landed on the password box.
struct BrowserLoginPopup: View {
    let offer: BrowserLoginOffer
    let logins: [BrowserPassword]
    let scale: CGFloat
    let choose: (BrowserPassword) -> Void

    var body: some View {
        GeometryReader { geo in
            if let field = offer.fields.first(where: { $0.id == offer.activeID }) ?? offer.fields.first {
                let frame = BrowserSitePolicy.loginPopupFrame(
                    containerWidth: geo.size.width, containerHeight: geo.size.height,
                    fieldX: field.x * scale, fieldY: field.y * scale,
                    fieldWidth: field.width * scale, fieldHeight: field.height * scale,
                    loginCount: logins.count + (SystemAutoFill.enabled ? 1 : 0))
                let rect = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
                LoginPopupCard(site: offer.site, logins: logins, choose: choose,
                               useApple: SystemAutoFill.enabled ? {
                                   BrowserModel.shared.useSystemPasswords(for: offer)
                               } : nil)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.x, y: frame.y)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .contentShape(LoginCardShape(rect: rect))
            }
        }
    }
}

private struct LoginCardShape: Shape {
    var rect: CGRect
    func path(in bounds: CGRect) -> Path { Path(rect) }
}

private struct LoginPopupCard: View {
    let site: String
    let logins: [BrowserPassword]
    let choose: (BrowserPassword) -> Void
    let useApple: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Saved logins for \(BrowserPasswordStore.normalize(site))")
                .font(.app(11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(logins) { login in
                        Button { choose(login) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "person.circle")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(login.username).font(.app(13)).lineLimit(1)
                                    Text("Password saved").font(.app(10)).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Fill \(login.username)")
                        .padding(.vertical, 5).padding(.horizontal, 6)
                    }
                    if let useApple {
                        Button(action: useApple) {
                            HStack(spacing: 8) {
                                Image(systemName: "key")
                                    .foregroundStyle(.secondary)
                                Text("Apple Passwords…").font(.app(13)).lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Use Apple Passwords for this box")
                        .padding(.vertical, 5).padding(.horizontal, 6)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 1))
        .shadow(radius: 6, y: 3)
    }
}

/// Anchored popup offering recent one-time verification codes detected in Frequency Mail.
/// Clicking a code fills either a single OTP input or a split digit row, with a fallback row
/// to hand off to macOS Messages / Apple Mail AutoFill (`SystemAutoFill`).
struct BrowserOTPPopup: View {
    let offer: BrowserOTPOffer
    let scale: CGFloat
    let choose: (MailOTPCandidate) -> Void
    let useSystem: (() -> Void)?

    var body: some View {
        GeometryReader { geo in
            let boxes = offer.fields
            if let anchor = AutoFillLogic.union(boxes.map { (x: $0.x, y: $0.y, width: $0.width, height: $0.height) }) {
                let rowCount = offer.candidates.count + (useSystem != nil ? 1 : 0)
                let base = BrowserSitePolicy.loginPopupFrame(
                    containerWidth: geo.size.width, containerHeight: geo.size.height,
                    fieldX: anchor.x * scale, fieldY: anchor.y * scale,
                    fieldWidth: anchor.width * scale, fieldHeight: anchor.height * scale,
                    loginCount: max(1, rowCount))
                // Add room for the OTP card header so 1 candidate never feels cramped, clamped to container bounds.
                let maxHeight = max(40, geo.size.height - 16)
                let height = min(max(base.height, min(300, base.height + 24)), maxHeight)
                let y = max(8, min(base.y, max(8, geo.size.height - height - 8)))
                let rect = CGRect(x: base.x, y: y, width: base.width, height: height)
                OTPPopupCard(candidates: offer.candidates, choose: choose, useSystem: useSystem)
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                    .contentShape(LoginCardShape(rect: rect))
            }
        }
    }
}

private struct OTPPopupCard: View {
    let candidates: [MailOTPCandidate]
    let choose: (MailOTPCandidate) -> Void
    let useSystem: (() -> Void)?

    private func localizedAge(_ tsMS: Int64, nowMS: Int64) -> String {
        let lang = AppLanguageManager.shared
        guard let minutes = MailOTPLogic.relativeAgeMinutes(tsMS: tsMS, nowMS: nowMS) else {
            return lang.tr("Just now")
        }
        return String(format: lang.tr("%dm ago"), minutes)
    }

    var body: some View {
        let lang = AppLanguageManager.shared
        let nowMS = Int64(Date().timeIntervalSince1970 * 1000)
        VStack(alignment: .leading, spacing: 4) {
            Text(lang.tr("Codes from Frequency Mail"))
                .font(.app(11, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(candidates) { item in
                        let sender = item.senderLabel == "Frequency Mail" ? lang.tr("Frequency Mail") : item.senderLabel
                        Button { choose(item) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "envelope.badge.shield.half.filled")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.formattedCode)
                                        .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                        .lineLimit(1)
                                    Text("\(sender) · \(localizedAge(item.tsMS, nowMS: nowMS))")
                                        .font(.app(10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(format: lang.tr("Fill code %@ from %@"), item.code, sender))
                        .padding(.vertical, 5).padding(.horizontal, 6)
                    }
                    if let useSystem {
                        Button(action: useSystem) {
                            HStack(spacing: 8) {
                                Image(systemName: "message")
                                    .foregroundStyle(.secondary)
                                Text(lang.tr("Messages / Apple Mail…"))
                                    .font(.app(12.5))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(lang.tr("Use Messages or Apple Mail AutoFill"))
                        .padding(.vertical, 5).padding(.horizontal, 6)
                    }
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.regularMaterial))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 1))
        .shadow(radius: 6, y: 3)
    }
}
