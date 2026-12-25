import SwiftUI

/// Settings → Mail: Google setup, add accounts, undo-send window, signatures, quick replies.
struct MailSettings: View {
    @Environment(AppModel.self) private var model
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var projectID = ""
    @State private var configured = false
    @State private var pubsub = false
    @State private var status = ""
    @State private var showGmail = false
    @State private var showIMAP = false
    @AppStorage("mail.undoSeconds") private var undoSeconds = 10
    @AppStorage("mail.templates") private var templatesRaw = "Thanks, got it!\nI'll get back to you shortly.\nSounds good — see you then."

    var body: some View {
        SettingsForm(section: "Mail") {
            Section {
                StudioSectionHeader(section: "Mail")
            }

            Section {
                if configured {
                    LabeledContent("Google Cloud project", value: projectID.isEmpty ? "—" : projectID)
                    PushStatusRow()
                }
                TextField("OAuth client ID", text: $clientID, prompt: Text("…apps.googleusercontent.com"))
                SecureField("OAuth client secret", text: $clientSecret, prompt: Text(configured ? "(saved, leave blank to keep)" : ""))
                TextField("Project ID", text: $projectID, prompt: Text("e.g. frequency-mail-12345"))
                HStack {
                    Button(configured ? "Update" : "Save") { Task { await saveApp() } }
                        .disabled(clientID.isEmpty || (!configured && clientSecret.isEmpty))
                    Spacer()
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                SettingsHeader(SettingsIndex.mailGoogle)
            } footer: {
                Text("One-time setup for all Gmail accounts. You create a free Google Cloud project, so mail goes straight from Google to this Mac — no one else's servers. Guide: docs/gmail-setup.md in the Frequency folder.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section {
                ForEach(model.mailAccounts) { a in
                    HStack {
                        NetworkBadge(network: a.network, size: 18)
                        Text(a.remoteID)
                        Spacer()
                        if a.network == "gmail" && configured && !pubsub && !projectID.isEmpty {
                            Button("Turn on instant push") { Task { await setupPush(a.id) } }.controlSize(.small)
                        }
                        Button("Remove", role: .destructive) { confirmRemove(a) }.controlSize(.small)
                    }
                }
                AddMailAccountButtons(googleReady: configured, showGmail: $showGmail, showIMAP: $showIMAP)
            } header: {
                SettingsHeader(SettingsIndex.mailAccounts)
            }

            Section {
                Picker("Undo Send window", selection: $undoSeconds) {
                    Text("5 seconds").tag(5); Text("10 seconds").tag(10); Text("20 seconds").tag(20); Text("30 seconds").tag(30)
                }
                .onChange(of: undoSeconds) { _, v in
                    Task { try? await model.core.call("settings.set", ["key": "mail.undo_seconds", "value": String(v)]) }
                }
            } header: {
                SettingsHeader(SettingsIndex.mailUndo)
            }

            Section {
                ForEach(model.mailAccounts) { a in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(a.remoteID).font(.caption).foregroundStyle(.secondary)
                        SignatureField(accountID: a.id)
                    }
                }
            } header: {
                SettingsHeader(SettingsIndex.mailSignatures)
            }

            Section {
                StudioTextEditor(text: $templatesRaw, height: 86)
            } header: {
                SettingsHeader(SettingsIndex.mailQuick)
            } footer: {
                SettingHelp("One quick reply per line.")
            }
        }
        .task { await load() }
        .sheet(isPresented: $showGmail) { AddGmailSheet(isPresented: $showGmail).environment(model) }
        .sheet(isPresented: $showIMAP) { AddIMAPSheet(isPresented: $showIMAP).environment(model) }
        .onChange(of: model.accounts) { Task { await load() } }
    }

    private func load() async {
        guard let r = try? await model.core.call("gmail.getApp") as? [String: Any] else { return }
        configured = r["configured"] as? Bool ?? false
        pubsub = r["pubsub"] as? Bool ?? false
        clientID = r["client_id"] as? String ?? ""
        projectID = r["project_id"] as? String ?? ""
    }

    private func saveApp() async {
        var secret = clientSecret
        if secret.isEmpty && configured { secret = "__keep__" }
        do {
            if secret == "__keep__" {
                status = "Enter the secret again to change the client."
                return
            }
            try await model.core.call("gmail.setApp", ["client_id": clientID, "client_secret": secret, "project_id": projectID])
            clientSecret = ""
            status = "Saved"
            await load()
        } catch {
            status = error.localizedDescription
        }
    }

    private func setupPush(_ id: Int64) async {
        do {
            try await model.core.call("gmail.setupPubSub", ["account_id": id])
            status = "Instant push is on"
            await load()
        } catch {
            status = error.localizedDescription
        }
    }

    private func confirmRemove(_ a: Account) {
        let alert = NSAlert()
        alert.messageText = "Remove \(a.remoteID) from Frequency?"
        alert.informativeText = "Its mail is deleted from this Mac only. Nothing is deleted from your mailbox."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            Task { try? await model.core.call("accounts.remove", ["account_id": a.id]); model.reloadAll() }
        }
    }
}

struct SignatureField: View {
    let accountID: Int64
    @State private var text = ""
    var body: some View {
        StudioTextEditor(text: $text, height: 62)
            .onAppear { text = UserDefaults.standard.string(forKey: "mail.signature.\(accountID)") ?? "" }
            .onChange(of: text) { _, v in UserDefaults.standard.set(v, forKey: "mail.signature.\(accountID)") }
    }
}

struct AddMailAccountButtons: View {
    let googleReady: Bool
    @Binding var showGmail: Bool
    @Binding var showIMAP: Bool
    var body: some View {
        HStack {
            Button("Add Gmail account…") { showGmail = true }.disabled(!googleReady)
                .help(googleReady ? "" : "Finish Google setup above first")
            Button("Add other email (IMAP)…") { showIMAP = true }
        }
    }
}

struct AddGmailSheet: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool
    @State private var ownsProject = false
    @State private var work = false
    @State private var error = ""
    @State private var waiting = false
    @State private var before: Set<Int64> = []
    @State private var added: String?
    private func dismiss() { isPresented = false }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add a Gmail account").font(.title3.weight(.semibold))
            Text("Your browser opens Google's sign-in page. Sign in and allow access. Frequency never sees your password.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("This account owns my Google Cloud project (turns on instant push for all accounts)", isOn: $ownsProject)
            Toggle("This is a Work account", isOn: $work)
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red) }
            if let added {
                Label("Added \(added). Importing the last 30 days…", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
            } else if waiting {
                Label("Waiting for you to finish in the browser…", systemImage: "hourglass").font(.callout)
            }
            HStack {
                Spacer()
                Button(waiting || added != nil ? "Close" : "Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Sign in with Google") { Task { await begin() } }.buttonStyle(.borderedProminent).disabled(waiting)
            }
        }
        .padding(22).frame(width: 460)
        .onAppear { before = Set(model.accounts.map(\.id)) }
        .onChange(of: model.accounts) { _, now in
            guard waiting, let a = now.first(where: { $0.network == "gmail" && !before.contains($0.id) }) else { return }
            added = a.remoteID
            waiting = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { dismiss() }
        }
    }

    private func begin() async {
        do {
            let r = try await model.core.call("gmail.beginAuth", ["pubsub": ownsProject, "space": work ? "work" : "personal"]) as? [String: Any]
            if let s = r?["url"] as? String, let url = URL(string: s) {
                AppModel.shared.openLink(url)
                waiting = true
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct AddIMAPSheet: View {
    @Environment(AppModel.self) private var model
    @Binding var isPresented: Bool
    private func dismiss() { isPresented = false }
    @State private var email = ""
    @State private var name = ""
    @State private var username = ""
    @State private var password = ""
    @State private var imapHost = ""
    @State private var imapPort = 993
    @State private var smtpHost = ""
    @State private var smtpPort = 587
    @State private var work = true
    @State private var error = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add other email").font(.title3.weight(.semibold))
            Text("Works with any provider (Microsoft 365, Zoho, Fastmail, iCloud…). Many need an app password: create one in your provider's security settings.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                TextField("Email", text: $email).onChange(of: email) { _, v in guess(v) }
                TextField("Your name", text: $name)
                TextField("Username (if not the email)", text: $username)
                SecureField("Password / app password", text: $password)
                HStack { TextField("IMAP server", text: $imapHost); TextField("Port", value: $imapPort, format: .number.grouping(.never)).frame(width: 70) }
                HStack { TextField("SMTP server", text: $smtpHost); TextField("Port", value: $smtpPort, format: .number.grouping(.never)).frame(width: 70) }
                Toggle("Work account", isOn: $work)
            }
            if !error.isEmpty { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(busy ? "Checking…" : "Add") { Task { await add() } }
                    .buttonStyle(.borderedProminent).disabled(busy || email.isEmpty || password.isEmpty || imapHost.isEmpty || smtpHost.isEmpty)
            }
        }
        .padding(22).frame(width: 500)
    }

    /// Fill in well-known servers from the domain.
    private func guess(_ e: String) {
        guard let domain = e.split(separator: "@").last.map(String.init)?.lowercased(), e.contains("@") else { return }
        let known: [String: (String, String)] = [
            "outlook.com": ("outlook.office365.com", "smtp.office365.com"), "hotmail.com": ("outlook.office365.com", "smtp.office365.com"),
            "icloud.com": ("imap.mail.me.com", "smtp.mail.me.com"), "me.com": ("imap.mail.me.com", "smtp.mail.me.com"),
            "fastmail.com": ("imap.fastmail.com", "smtp.fastmail.com"), "zoho.com": ("imap.zoho.com", "smtp.zoho.com"),
            "yahoo.com": ("imap.mail.yahoo.com", "smtp.mail.yahoo.com"),
        ]
        if let k = known[domain] { imapHost = k.0; smtpHost = k.1 }
        else if imapHost.isEmpty || imapHost.hasPrefix("imap.") { imapHost = "imap." + domain; smtpHost = "smtp." + domain }
    }

    private func add() async {
        busy = true
        defer { busy = false }
        do {
            try await model.core.call("imap.add", [
                "email": email, "name": name, "username": username, "password": password,
                "imap_host": imapHost, "imap_port": imapPort, "smtp_host": smtpHost, "smtp_port": smtpPort,
                "space": work ? "work" : "personal",
            ])
            password = ""
            model.reloadAll()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}


/// Live instant-push health: is the push channel open, how many mailboxes are registered, last push.
struct PushStatusRow: View {
    @Environment(AppModel.self) private var model
    @State private var s: [String: Any] = [:]

    var body: some View {
        let active = s["active"] as? Bool ?? false
        let configured = s["configured"] as? Bool ?? false
        let watched = (s["watched"] as? NSNumber)?.intValue ?? 0
        let accounts = (s["accounts"] as? NSNumber)?.intValue ?? 0
        let lastPush = (s["last_push_ms"] as? NSNumber)?.int64Value ?? 0
        let err = s["error"] as? String ?? ""
        LabeledContent("Instant push") {
            VStack(alignment: .trailing, spacing: 2) {
                if !configured {
                    Text("Off: checks every 20 s").foregroundStyle(.secondary)
                } else if active {
                    Label("On: \(watched) of \(accounts) mailboxes", systemImage: "bolt.fill").foregroundStyle(.green)
                    Text(lastPush > 0 ? "Last push " + Date(timeIntervalSince1970: Double(lastPush) / 1000).formatted(.relative(presentation: .named)) : "Waiting for the first new email…")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Label("Connecting…", systemImage: "bolt.slash").foregroundStyle(.orange)
                    if !err.isEmpty { Text(err).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                if let r = try? await model.core.call("gmail.status") as? [String: Any] { s = r }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}
