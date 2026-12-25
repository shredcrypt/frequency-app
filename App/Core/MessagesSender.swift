import Carbon
import Foundation

enum IMessageSendError: Error, CustomStringConvertible {
    case script(String)
    var description: String {
        switch self { case .script(let s): return s }
    }
}

/// Sends through Messages.app with a compiled AppleScript whose handlers are called with typed
/// Apple Event parameters — the message text is never spliced into script source, so it can't inject code.
@MainActor
final class MessagesSender {
    static let shared = MessagesSender()

    private let source = """
    on sendToChat(chatGUID, msgText)
        tell application "Messages"
            send msgText to chat id chatGUID
        end tell
    end sendToChat

    on sendToHandle(handleID, msgText, useSMS)
        tell application "Messages"
            if useSMS then
                set svc to 1st account whose service type = SMS
            else
                set svc to 1st account whose service type = iMessage
            end if
            send msgText to participant handleID of svc
        end tell
    end sendToHandle

    on sendFileToChat(chatGUID, filePath)
        tell application "Messages"
            send (POSIX file filePath) to chat id chatGUID
        end tell
    end sendFileToChat
    """

    private lazy var script: NSAppleScript? = {
        let s = NSAppleScript(source: source)
        var err: NSDictionary?
        s?.compileAndReturnError(&err)
        return s
    }()

    func send(chatGUID: String, text: String, files: [String]) throws {
        if !text.isEmpty {
            do {
                try call("sendtochat", [chatGUID, text])
            } catch {
                // 1:1 chats: guid is "<service>;-;<handle>". Fall back to addressing the participant.
                let parts = chatGUID.components(separatedBy: ";")
                guard parts.count == 3, parts[1] == "-" else { throw error }
                let sms = parts[0] == "SMS" || parts[0] == "RCS"
                try call("sendtohandle", [parts[2], text, sms])
            }
        }
        for f in files { try call("sendfiletochat", [chatGUID, f]) }
    }

    private func call(_ handler: String, _ args: [Any]) throws {
        guard let script else { throw IMessageSendError.script("AppleScript failed to compile") }
        let list = NSAppleEventDescriptor.list()
        for (i, a) in args.enumerated() {
            let d: NSAppleEventDescriptor
            switch a {
            case let b as Bool: d = NSAppleEventDescriptor(boolean: b)
            default: d = NSAppleEventDescriptor(string: "\(a)")
            }
            list.insert(d, at: i + 1)
        }
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: NSAppleEventDescriptor.currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: handler), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(list, forKeyword: keyDirectObject)
        var err: NSDictionary?
        script.executeAppleEvent(event, error: &err)
        if let err {
            let msg = err[NSAppleScript.errorMessage] as? String ?? "\(err)"
            let num = err[NSAppleScript.errorNumber] as? Int ?? 0
            if num == -1743 {
                throw IMessageSendError.script("Frequency isn't allowed to control Messages. Allow it in System Settings → Privacy & Security → Automation.")
            }
            throw IMessageSendError.script(msg)
        }
    }
}
