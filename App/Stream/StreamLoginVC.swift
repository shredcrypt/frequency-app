import AppKit

/// Sign in with a Stremio account. The password is sent once to Stremio and never stored;
/// only the sign-in key Stremio returns is kept (in the StreamKeychain).
final class StreamLoginVC: NSViewController, StreamScreen, NSTextFieldDelegate {
    weak var owner: StreamMainWindow?
    var main: StreamMainWindow? { owner }
    private let email = NSTextField()
    private let password = NSSecureTextField()
    private let signInButton = NSButton()
    private let spinner = NSProgressIndicator()
    private let message = StreamTheme.label("", size: 13, color: NSColor.systemOrange, lines: 0)
    private let error = StreamTheme.label("", size: 13, color: NSColor.systemRed, lines: 0)

    override func loadView() {
        let root = StreamColorView(StreamTheme.bg)
        view = root

        let title = StreamTheme.label("Stream", size: 34, weight: .bold, color: .white)
        let subtitle = StreamTheme.label("Sign in with your Stremio account to see your library,\ncontinue watching and your add-ons.",
                                   size: 14, color: StreamTheme.dim, lines: 0)
        subtitle.alignment = .center

        for f in [email, password] as [NSTextField] {
            f.controlSize = .large
            f.font = .systemFont(ofSize: 15)
            f.bezelStyle = .roundedBezel
            f.delegate = self
            f.translatesAutoresizingMaskIntoConstraints = false
            f.widthAnchor.constraint(equalToConstant: 320).isActive = true
        }
        email.placeholderString = "Email"
        email.contentType = .username
        password.placeholderString = "Password"
        password.contentType = .password
        password.target = self
        password.action = #selector(signIn)

        signInButton.title = "Sign In"
        signInButton.bezelStyle = .push
        signInButton.controlSize = .large
        signInButton.bezelColor = StreamTheme.accent
        signInButton.keyEquivalent = "\r"
        signInButton.target = self
        signInButton.action = #selector(signIn)
        signInButton.translatesAutoresizingMaskIntoConstraints = false
        signInButton.widthAnchor.constraint(equalToConstant: 320).isActive = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false

        for l in [message, error] {
            l.alignment = .center
            l.widthAnchor.constraint(lessThanOrEqualToConstant: 360).isActive = true
        }

        let create = NSButton(title: "No account yet? Create one free at stremio.com", target: self, action: #selector(createAccount))
        create.isBordered = false
        create.contentTintColor = StreamTheme.accent
        let forgot = NSButton(title: "Forgot your password?", target: self, action: #selector(forgotPassword))
        forgot.isBordered = false
        forgot.contentTintColor = StreamTheme.dim
        let guest = NSButton(title: "Look around without an account", target: self, action: #selector(guestMode))
        guest.isBordered = false
        guest.contentTintColor = StreamTheme.dim

        let stack = NSStackView(views: [title, subtitle, message, email, password, error, signInButton, spinner, create, forgot, guest])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.setCustomSpacing(26, after: subtitle)
        stack.setCustomSpacing(20, after: spinner)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -20),
        ])
        message.stringValue = StreamAccount.shared.signInMessage ?? ""
        message.isHidden = message.stringValue.isEmpty
        error.isHidden = true
        email.stringValue = StreamDefaults.shared.string(forKey: "lastEmail") ?? ""
    }

    var firstResponderView: NSView? { email.stringValue.isEmpty ? email : password }

    func willHide() { password.stringValue = "" }

    private func setBusy(_ busy: Bool) {
        signInButton.isEnabled = !busy
        email.isEnabled = !busy
        password.isEnabled = !busy
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
    }

    private func showError(_ text: String) {
        error.stringValue = text
        error.isHidden = false
    }

    @objc private func signIn() {
        let e = email.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let p = password.stringValue
        guard !e.isEmpty, e.contains("@") else { showError("Type the email address of your Stremio account."); view.window?.makeFirstResponder(email); return }
        guard !p.isEmpty else { showError("Type your Stremio password."); view.window?.makeFirstResponder(password); return }
        error.isHidden = true
        message.isHidden = true
        setBusy(true)
        StreamDefaults.shared.set(e, forKey: "lastEmail")
        Task {
            do {
                try await StreamAccount.shared.signIn(email: e, password: p)
                // StreamMainWindow switches to Home on success.
            } catch {
                setBusy(false)
                password.stringValue = ""
                let text = (error as? LocalizedError)?.errorDescription ?? "Couldn't sign in. Please try again."
                showError(text)
                AppLog.write("stream: sign-in failed: \(text)")
                view.window?.makeFirstResponder(password)
            }
        }
    }

    @objc private func createAccount() { AppModel.shared.openLink(URL(string: "https://www.stremio.com/register")!) }
    @objc private func forgotPassword() { AppModel.shared.openLink(URL(string: "https://www.stremio.com/reset-password")!) }
    @objc private func guestMode() { StreamAccount.shared.startGuest() }
}
