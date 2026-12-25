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
