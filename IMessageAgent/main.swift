// IMessageAgent — sandboxed, network-less helper.
// Reads ~/Library/Messages/chat.db (read-only), watches it for new rows, resolves contact names,
// and sends through Messages.app via AppleScript. Talks JSON lines over stdin/stdout with frequency-core.
import Foundation

NoNetwork.lockDown() // first thing: this process can never touch the network
if CommandLine.arguments.contains("--check-network-lock") {
    print(NoNetwork.isLocked ? "network blocked" : "NETWORK OPEN")
    exit(0)
}

if CommandLine.arguments.contains("--probe") {
    let dir = realHome + "/Library/Messages"
    let fd = open(dir + "/chat.db", O_RDONLY)
    let e = errno
    let list = (try? FileManager.default.contentsOfDirectory(atPath: dir).sorted().joined(separator: ", ")) ?? "dir unreadable (errno \(errno))"
    print("chat.db open: \(fd >= 0 ? "OK" : "errno \(e)"); dir: \(list)")
    exit(0)
}

let rpc = RPC()
let contacts = ContactsIndex()
var reader: ChatDBReader?
var watcher: ChatDBWatcher?

func emitState(_ state: String, _ detail: String = "") {
    rpc.emit("state", ["State": state, "Detail": detail])
}

func startReading(sinceRowID: Int64, backfillDays: Int) {
    do {
        let r = try ChatDBReader(contacts: contacts)
        reader = r
        emitState("connected", "")
        var cursor = sinceRowID
        if cursor == 0 {
            cursor = r.backfill(days: backfillDays) { batch in rpc.emit("messages", batch) }
        }
        let w = ChatDBWatcher(reader: r, from: cursor) { batch in rpc.emit("messages", batch) }
        w.onReceipts = { changed in rpc.emit("receipts", changed) }
        w.onEdits = { changed in rpc.emit("edits", changed) }
        watcher = w
        w.start()
    } catch ChatDBError.noAccess {
        emitState("needs_login", "Give Frequency Full Disk Access: System Settings → Privacy & Security → Full Disk Access, then turn on Frequency.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { startReading(sinceRowID: sinceRowID, backfillDays: backfillDays) }
    } catch {
        emitState("error", "\(error)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { startReading(sinceRowID: sinceRowID, backfillDays: backfillDays) }
    }
}

rpc.handler = { method, params, reply in
    switch method {
    case "start":
        let since = (params["since_rowid"] as? NSNumber)?.int64Value ?? 0
        let days = (params["backfill_days"] as? NSNumber)?.intValue ?? 30
        reply(nil, nil)
        DispatchQueue.main.async {
            contacts.load()
            startReading(sinceRowID: since, backfillDays: days)
        }
    case "avatar":
        let handle = params["handle"] as? String ?? ""
        let dir = params["dir"] as? String ?? ""
        DispatchQueue.main.async { reply(["path": contacts.avatar(for: handle, dir: dir)], nil) }
    case "send":
        guard let chat = params["chat_guid"] as? String else { reply(nil, "missing chat"); return }
        let text = params["text"] as? String ?? ""
        let files = params["files"] as? [String] ?? []
        DispatchQueue.main.async {
            do {
                try MessagesSender.shared.send(chatGUID: chat, text: text, files: files)
                reply([:], nil)
            } catch {
                reply(nil, "\(error)")
            }
        }
    default:
        reply(nil, "unknown method \(method)")
    }
}

rpc.start()
dispatchMain()
