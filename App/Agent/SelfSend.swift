import Foundation

/// Checks that sending files really works, with a real send, for background asks (`self-send` …).
/// It uses the same code as the message box. Every step goes through the engine's `only_me` guard,
/// which asks Signal or WhatsApp who is in the chat and refuses unless it is only the person themselves.
@MainActor
enum SelfSend {
    static func run(_ job: AgentJob.Request) async -> [String: Any] {
        let model = AppModel.shared
        do {
            if job.op == "self-send" {
                let r = try await model.core.call("self.chat", ["network": job.site, "title": job.to]) as? [String: Any]
                guard let chat = (r?["chat_id"] as? NSNumber)?.int64Value else { return ["ok": false, "error": "No such chat."] }
                AppLog.write("self check: sending \(job.files.count) file(s) to your own \(job.site) chat")
                if job.files.isEmpty {
                    let m = try await model.core.call("chat.send", ["chat_id": chat, "text": job.message, "surface": "frequency", "only_me": true]) as? [String: Any]
                    return ["ok": true, "items": [m?["message_id"] ?? NSNull()]]
                }
                let sent = await model.sendFiles(job.files.map { URL(fileURLWithPath: $0) }, caption: job.message, to: chat, surface: "frequency", onlyMe: true)
                var reply: [String: Any] = ["ok": sent.error == nil, "items": sent.ids, "chat": r?["title"] ?? ""]
                if let e = sent.error { reply["error"] = e }
                return reply
            }
            guard let id = Int64(job.to) else { return ["ok": false, "error": "No such message."] }
            switch job.op {
            case "self-check":
                var r = try await model.core.call("self.report", ["message_id": id, "fetch": job.again]) as? [String: Any] ?? [:]
                r["ok"] = true
                if let s = SendProgress.shared.steps[id] { r["uploaded"] = s.sent; r["upload_size"] = s.total }
                // What the conversation itself would show for it.
                if let (m, chat) = model.db?.message(id), let row = model.db?.messages(chatID: chat.id).first(where: { $0.id == m.id }) {
                    r["shown_in_chat"] = ["files": row.attachments.count, "kind": row.kind, "caption": row.body, "chat": chat.title]
                }
                return r
            case "self-stop":
                try await model.core.call("self.stop", ["message_id": id])
                return ["ok": true, "still_there": model.db?.message(id) != nil]
            default:
                try await model.core.call("self.unsend", ["message_id": id])
                return ["ok": true]
            }
        } catch { return ["ok": false, "error": error.localizedDescription] }
    }
}
