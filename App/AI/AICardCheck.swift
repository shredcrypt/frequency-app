import AppKit
import SwiftUI

/// Test app only (`--capture-visuals <dir> --ai-cards`): draws the AI reply pop-up in each state it
/// can be in (backup writer, not checked, may not fit, failures with their reasons, drafting) and the
/// Settings → AI backup keys, all in windows far off every display, and saves a PNG of each. Checks
/// that each card is a sane size and that its failure text isn't cut. Nothing is sent and no pop-up
/// window is ever put on screen.
@MainActor
enum AICardCheck {
    static func runIfAsked() -> Bool {
        let args = CommandLine.arguments
        guard AppHome.isTestApp(AppHome.bundleID), args.contains("--ai-cards"),
              let i = args.firstIndex(of: "--capture-visuals"), args.indices.contains(i + 1) else { return false }
        NSApp.setActivationPolicy(.accessory)
        let dir = args[i + 1]
        Task { await run(URL(fileURLWithPath: dir, isDirectory: true)) }
        return true
    }

    private static func run(_ out: URL) async {
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        var failures: [String] = []
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            AppLog.write("check ai-cards: \(ok ? "PASS" : "FAIL") \(name)\(detail.isEmpty ? "" : " (\(detail))")")
            if !ok { failures.append(name) }
        }
        let now = Int64((Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 + 3 * 3600 + 8 * 60) * 1000) // 3:08 AM, just before the times in the texts
        func card(_ draft: String, state: CardDraftState, checked: Bool = false, note: String = "", alts: [String] = [], model: String = "") -> OverlayCard {
            OverlayCard(id: 7, title: "Sam", network: "signal", isGroup: false,
                        messages: [OverlayMsg(id: 1, sender: "Sam", text: "omg my flight got cancelled", ts: now - 120_000),
                                   OverlayMsg(id: 2, sender: "Sam", text: "stuck in Doha till tomorrow 😭", ts: now - 60_000)],
                        draft: draft, originalDraft: draft, draftModel: model, alternatives: alts,
                        checked: checked, checkNote: note, draftState: state)
        }
        let backupDraft = AIDraft(chatID: 7, text: "nooo that's brutal, at least Doha airport is nice to be stuck in", model: "groq:openai/gpt-oss-120b",
                                  context: 42, latencyMs: 3200, alternatives: ["ugh no, do they at least give you a hotel?"], checked: true, forMessage: 2, basedOn: 2)
        var backup = card("", state: .drafting)
        backup.apply(backupDraft, force: false)
        // Groq turned its saved key down: the draft came from Google, and the card says so once, with the step.
        var keyRefusedDraft = AIDraft(chatID: 7, text: "nooo that's brutal, at least Doha airport is nice to be stuck in", model: "google:gemma-4-31b-it",
                                  context: 42, latencyMs: 3600, alternatives: ["ugh no, do they at least give you a hotel?"], checked: true, forMessage: 2, basedOn: 2)
        keyRefusedDraft.keyProblem = "Groq refuses this key. Replace it with a new one."
        var keyRefused = card("", state: .drafting)
        keyRefused.apply(keyRefusedDraft, force: false)
        var editedThenNew = backup
        editedThenNew.type("nooo that's brutal 😭 want me to call?")
        editedThenNew.receive(OverlayMsg(id: 3, sender: "Sam", text: "nvm they put me on another one!!", ts: now), maxMessages: 6, drafting: true)
        var offeredNew = editedThenNew
        offeredNew.apply(AIDraft(chatID: 7, text: "wait what, that's so lucky", model: "groq:openai/gpt-oss-120b", context: 43, latencyMs: 1900,
                                 alternatives: ["omg finally, when do you land?"], checked: true, forMessage: 3, basedOn: 3), force: false)
        // The engine's own words: core/internal/ai/failure_test.go fails if these and they differ.
        let outMessage = "OpenRouter's free AI requests are used up until 8:00 AM. Add a free Groq or Google key to keep getting drafts. Frequency tries again then."
        let busyMessage = "OpenRouter's free AI requests for today are used up, and the backups are busy. Frequency tries again at 3:12 AM."
        let allOut = "All the free AI requests are used up for now. The next one can be used at 3:10 AM. Frequency tries again then."
        let busyOpenRouter = "The free AI models are busy. Frequency tries again at 3:11 AM."
        var offeredUnchecked = editedThenNew
        offeredUnchecked.apply(AIDraft(chatID: 7, text: "wait what, that's so lucky", model: "groq:openai/gpt-oss-120b",
                                       checkProblem: "not checked: the check ran out of time", forMessage: 3, basedOn: 3), force: false)
        var unsent = backup
        unsent.waiting = 9
        unsent.notSent("Signal isn't connected", text: "nooo that's brutal", message: 4)
        var unsentOutdated = unsent
        unsentOutdated.receive(OverlayMsg(id: 5, sender: "Sam", text: "nvm they put me on another one!!", ts: now), maxMessages: 6, drafting: true)
        var rewriting = card("so what's the plan tonight", state: .ready("gemma-4-31b-it"), note: "ignores that her flight was cancelled",
                             alts: ["ugh no, do they at least give you a hotel?"], model: "google/gemma-4-31b-it:free")
        rewriting.draftState = .drafting
        var noKey = card("", state: .failed(outMessage))
        noKey.needsKey = true
        func waiting(_ c: OverlayCard) -> OverlayCard { var c = c; c.failedUntil = Date().addingTimeInterval(600); return c }
        let states: [(String, OverlayCard, [String])] = [
            ("01-backup-checked", backup, ["From the Groq backup", "Checked: fits this moment"]),
            ("02-not-checked", card("haha no way, Doha again?", state: .ready("gemma-4-31b-it"), note: "not checked: the check ran out of time",
                                    model: "google/gemma-4-31b-it:free"), ["Not checked: the check ran out of time"]),
            ("03-may-not-fit", card("so what's the plan tonight", state: .ready("gemma-4-31b-it"), note: "ignores that her flight was cancelled",
                                    model: "google/gemma-4-31b-it:free"), ["May not fit: ignores that her flight was cancelled"]),
            ("04-openrouter-out-no-keys", noKey, ["used up until 8:00 AM", "free Groq or Google key", "tries again then"]),
            ("05-everything-out", waiting(card("", state: .failed(allOut))), ["All the free AI requests", "3:10 AM"]),
            ("05b-backups-busy", waiting(card("", state: .failed(busyMessage))), ["backups are busy", "3:12 AM"]),
            ("05c-busy-keeps-draft", waiting(card("haha no way, Doha again?", state: .failed(busyOpenRouter), checked: true, model: "google/gemma-4-31b-it:free")), ["3:11 AM"]),
            ("06-drafting", card("", state: .drafting), []),
            ("08-edited-then-they-wrote-again", editedThenNew, ["They wrote again after you started this reply", "Edited by you"]),
            ("13-not-sent", unsent, ["Signal isn't connected"]),
            ("13b-not-sent-then-they-wrote-again", unsentOutdated, ["Signal isn't connected", "They wrote again"]),
            ("14-offered-not-checked", offeredUnchecked, ["Not checked: the check ran out of time"]),
            ("15-writing-a-new-one", rewriting, ["writing", "May not fit: ignores that her flight was cancelled", "ugh no"]),
            ("09-new-draft-offered", offeredNew, ["They wrote again after you started this reply"]),
            ("16-backup-key-refused", keyRefused, ["From the Google AI Studio backup", "Groq refuses this key", "Checked: fits this moment"]),
        ]
        for (name, c, needles) in states {
            check("\(name) label", needles.allSatisfy { n in
                "\(c.notes)".replacingOccurrences(of: "\\'", with: "'").contains(n) // (a printed enum escapes ')
            }, needles.joined(separator: ", "))
            let size = capture(AIOverlayCardSnapshotView(card: c).environment(AppModel.shared), width: 456, to: out.appendingPathComponent("\(name).png"))
            check("\(name) size", size.width >= 420 && size.height >= 180 && size.height <= 700, "\(Int(size.width))x\(Int(size.height))")
        }
        // A failure text must show in full (the card grows), never be cut to a line or two.
        let short = capture(AIOverlayCardSnapshotView(card: card("", state: .failed("busy"))).environment(AppModel.shared), width: 456, to: nil)
        let long = capture(AIOverlayCardSnapshotView(card: card("", state: .failed(busyMessage))).environment(AppModel.shared), width: 456, to: nil)
        check("long failure text grows the card", long.height >= short.height + 12, "\(Int(short.height)) → \(Int(long.height))")
        // Four long messages: they scroll inside the card (nothing cut), and the box and Send stay on screen.
        let essay = String(repeating: "so basically the airline said the next flight is tomorrow night and I have to sort out a hotel myself which is honestly ridiculous. ", count: 6)
        var longOnes = backup
        longOnes.messages = (1...4).map { OverlayMsg(id: Int64($0), sender: "Sam", text: "\($0). " + essay, ts: now - Int64(5 - $0) * 60_000) }
        let tall = capture(AIOverlayCardSnapshotView(card: longOnes).environment(AppModel.shared), width: 456, to: out.appendingPathComponent("17-long-messages.png"))
        let one = capture(AIOverlayCardSnapshotView(card: backup).environment(AppModel.shared), width: 456, to: nil)
        var noMessages = backup
        noMessages.messages = []
        let bare = capture(AIOverlayCardSnapshotView(card: noMessages).environment(AppModel.shared), width: 456, to: nil)
        check("short messages show in full, without scrolling", one.height >= bare.height + 30, "\(Int(bare.height)) → \(Int(one.height))")
        check("long messages scroll inside the card", tall.height > one.height && tall.height <= one.height + 260 && tall.height <= 620, "\(Int(one.height)) → \(Int(tall.height))")

        // The bar above the message box, in the same states.
        let model = AppModel.shared, ai = AIDrafts.shared
        let chat = ChatRow(id: 9_100_030, accountID: 1, network: "signal", kind: "dm", title: "Sam", lastTS: 0, lastPreview: "", lastSender: "",
                           lastFromMe: false, unread: 0, markedUnread: false, pinned: false, archived: false, mutedUntil: 0, lowPriority: false, space: "", draft: "")
        func bar(_ name: String, inBox: Bool) -> CGSize {
            capture(AIDraftBar(chat: chat, inBox: inBox) { _ in }.environment(model).padding(.vertical, 8).background(Color(nsColor: .windowBackgroundColor)),
                    width: 620, to: out.appendingPathComponent("\(name).png"))
        }
        ai.drafts[chat.id] = AIDraft(chatID: chat.id, text: "so what's the plan tonight", model: "google/gemma-4-31b-it:free", latencyMs: 2000,
                                     alternatives: ["ugh that's awful, are you ok?"], checkProblem: "ignores that her flight was cancelled")
        let plain = bar("10-chat-may-not-fit", inBox: true)
        ai.drafts[chat.id] = AIDraft(chatID: chat.id, text: "haha no way, Doha again?", model: "google/gemma-4-31b-it:free", latencyMs: 2000, checked: true)
        ai.failed(chat.id, error: busyOpenRouter)
        let both = bar("11-chat-new-draft-failed", inBox: false)
        check("chat bar keeps a fitting draft beside the failure", both.height >= plain.height, "\(Int(plain.height)) → \(Int(both.height))")
        ai.drafting(chat.id)
        _ = bar("11b-chat-writing-a-new-one", inBox: true)
        ai.working.remove(chat.id)
        ai.forget(chat.id)
        ai.failed(chat.id, error: outMessage, needsKey: true)
        _ = bar("12-chat-no-keys", inBox: false)
        ai.forget(chat.id)

        let settings = capture(Form { AIBackupKeysSection() }.formStyle(.grouped).environment(AppModel.shared), width: 640,
                               to: out.appendingPathComponent("07-settings-backups.png"))
        check("settings backups size", settings.height > 120, "\(Int(settings.width))x\(Int(settings.height))")

        AppLog.write(failures.isEmpty ? "check ai-cards: ALL PASSED (pictures in \(out.path))" : "check ai-cards: FAILED [\(failures.joined(separator: ", "))]")
        AppLog.write("check ai-cards: done")
        NSApp.terminate(nil)
    }

    /// Draws a view in a borderless window far off every display and returns its size (and saves a PNG).
    private static func capture<V: View>(_ view: V, width: CGFloat, to url: URL?) -> CGSize {
        let host = NSHostingView(rootView: view.frame(width: width).fixedSize(horizontal: false, vertical: true))
        let size = host.fittingSize
        let win = NSWindow(contentRect: NSRect(x: -40_000, y: -40_000, width: width, height: max(size.height, 50)),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        win.identifier = NSUserInterfaceItemIdentifier("studio-ai-cards-check")
        win.appearance = NSAppearance(named: .darkAqua)
        win.isReleasedWhenClosed = false
        win.contentView = host
        win.setFrameOrigin(NSPoint(x: -40_000, y: -40_000))
        win.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
        win.displayIfNeeded()
        defer { win.contentView = nil; win.close() }
        guard let url else { return size }
        let bounds = host.bounds
        if let rep = host.bitmapImageRepForCachingDisplay(in: bounds) {
            host.cacheDisplay(in: bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                do { try png.write(to: url, options: .atomic) } catch {
                    AppLog.write("check ai-cards: couldn't save \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        return size
    }
}
