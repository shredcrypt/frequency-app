import Foundation

/// Plain-text helpers for the background `mail` ask. No app code in here, so the unit tests can use it.
enum AgentMailText {
    /// Linear-time O(n) HTML-to-plain-text stripper for email bodies.
    /// Avoids regex backtracking (ReDoS) and quadratic re-scanning on unclosed comments/tags,
    /// skips `<head>`/`<script>`/`<style>` blocks and comments without letting unclosed tags
    /// erase the rest of the message, respects quoted attributes, and decodes entities in one pass.
    /// The default length keeps 1 extra character, so callers can detect truncation at 6000.
    static func stripHTML(_ html: String, maxScanScalars: Int = 512_000, maxOutChars: Int = 6001) -> String {
        let scalars = Array(html.unicodeScalars.prefix(maxScanScalars))
        let count = scalars.count

        func lowerASCII(_ s: UnicodeScalar) -> UInt32 {
            let v = s.value
            return (v >= 65 && v <= 90) ? (v + 32) : v
        }
        func matchesCI(at index: Int, _ ascii: [UInt32]) -> Bool {
            guard index + ascii.count <= count else { return false }
            for k in 0..<ascii.count where lowerASCII(scalars[index + k]) != ascii[k] {
                return false
            }
            return true
        }
        func findClosingTag(_ tag: [UInt32], from start: Int) -> Int? {
            var j = start
            while j < count {
                if scalars[j].value == 60, j + 1 < count, scalars[j + 1].value == 47, matchesCI(at: j + 2, tag) {
                    var k = j + 2 + tag.count
                    while k < count, scalars[k].value == 32 || scalars[k].value == 9 || scalars[k].value == 10 || scalars[k].value == 13 {
                        k += 1
                    }
                    if k < count, scalars[k].value == 62 {
                        return k + 1
                    }
                }
                j += 1
            }
            return nil
        }
        func decodeEntity(_ raw: String) -> String? {
            switch raw {
            case "nbsp", "#160": return " "
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos", "#39", "#x27", "#X27": return "'"
            case "amp": return "&"
            case "#8216", "lsquo": return "‘"
            case "#8217", "rsquo": return "’"
            case "#8220", "ldquo": return "“"
            case "#8221", "rdquo": return "”"
            case "ndash", "#8211": return "–"
            case "mdash", "#8212": return "—"
            case "hellip", "#8230": return "…"
            case "bull", "#8226": return "•"
            case "copy", "#169": return "©"
            default:
                if raw.hasPrefix("#x") || raw.hasPrefix("#X"),
                   let code = UInt32(raw.dropFirst(2), radix: 16),
                   let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
                if raw.hasPrefix("#"),
                   let code = UInt32(raw.dropFirst(1), radix: 10),
                   let scalar = UnicodeScalar(code) {
                    return String(scalar)
                }
                return nil
            }
        }

        let hiddenTags: [[UInt32]] = [
            [104, 101, 97, 100],             // head
            [115, 99, 114, 105, 112, 116],   // script
            [115, 116, 121, 108, 101],       // style
        ]
        let breakEndTags: [[UInt32]] = [
            [112],           // p
            [100, 105, 118], // div
            [116, 114],      // tr
            [108, 105],      // li
            [104, 49],       // h1
            [104, 50],       // h2
            [104, 51],       // h3
            [104, 52],       // h4
            [104, 53],       // h5
            [104, 54],       // h6
        ]
        let brTag: [UInt32] = [98, 114]      // br

        var out = String()
        out.reserveCapacity(min(count, maxOutChars))
        var outCount = 0
        var pendingSpace = false
        var pendingNewline = false
        var commentCloseMissing = false
        var tagCloseMissing = false
        var hiddenCloseMissing = [false, false, false]

        func appendVisible(_ ch: Character) {
            if outCount >= maxOutChars { return }
            if ch == "\n" {
                if outCount > 0 { pendingNewline = true }
                pendingSpace = false
                return
            }
            if ch == " " || ch == "\t" || ch == "\r" {
                if outCount > 0 && !pendingNewline { pendingSpace = true }
                return
            }
            if pendingNewline {
                out.append("\n")
                outCount += 1
                pendingNewline = false
                pendingSpace = false
                if outCount >= maxOutChars { return }
            } else if pendingSpace {
                out.append(" ")
                outCount += 1
                pendingSpace = false
                if outCount >= maxOutChars { return }
            }
            out.append(ch)
            outCount += 1
        }

        var i = 0
        while i < count && outCount < maxOutChars {
            let v = scalars[i].value
            if v == 60 { // '<'
                // HTML comment: <!-- ... -->
                if i + 3 < count, scalars[i + 1].value == 33, scalars[i + 2].value == 45, scalars[i + 3].value == 45 {
                    if commentCloseMissing {
                        i += 4
                        appendVisible(" ")
                        continue
                    }
                    var j = i + 4
                    var closed = false
                    while j + 2 < count {
                        if scalars[j].value == 45, scalars[j + 1].value == 45, scalars[j + 2].value == 62 {
                            i = j + 3
                            closed = true
                            break
                        }
                        j += 1
                    }
                    if !closed {
                        commentCloseMissing = true
                        i += 4 // unclosed comment: skip only '<!--' so body text survives
                    }
                    appendVisible(" ")
                    continue
                }
                // Only scan as a tag when '<' is followed by an ASCII letter, '/', '!', or '?';
                // otherwise emit '<' literally so plain text like "price < 100 and tax > 10" is preserved.
                let nextVal: UInt32 = (i + 1 < count) ? scalars[i + 1].value : 0
                let startsTag = (nextVal >= 65 && nextVal <= 90) || (nextVal >= 97 && nextVal <= 122) || nextVal == 47 || nextVal == 33 || nextVal == 63
                if !startsTag || tagCloseMissing {
                    appendVisible("<")
                    i += 1
                    continue
                }
                var tagEnd = i + 1
                var quote: UInt32 = 0
                while tagEnd < count {
                    let tv = scalars[tagEnd].value
                    if quote != 0 {
                        if tv == quote { quote = 0 }
                    } else if tv == 34 || tv == 39 {
                        quote = tv
                    } else if tv == 62 {
                        break
                    }
                    tagEnd += 1
                }
                if tagEnd >= count {
                    // Unclosed '<' or unclosed quote: remember EOF miss in O(1) and emit literally
                    tagCloseMissing = true
                    appendVisible("<")
                    i += 1
                    continue
                }
                // Check for <head>/<script>/<style> block
                var matchedHiddenIndex: Int? = nil
                for (idx, ht) in hiddenTags.enumerated() where matchesCI(at: i + 1, ht) {
                    let after = i + 1 + ht.count
                    if after == tagEnd || scalars[after].value == 32 || scalars[after].value == 9 || scalars[after].value == 10 || scalars[after].value == 13 || scalars[after].value == 47 {
                        matchedHiddenIndex = idx
                        break
                    }
                }
                if let idx = matchedHiddenIndex {
                    if !hiddenCloseMissing[idx], let closeEnd = findClosingTag(hiddenTags[idx], from: tagEnd + 1) {
                        i = closeEnd
                    } else {
                        // Unclosed hidden tag: remember EOF miss in O(1) and skip only the opening tag
                        hiddenCloseMissing[idx] = true
                        i = tagEnd + 1
                    }
                    appendVisible(" ")
                    continue
                }
                // Check for <br> or closing block tags </p>, </div>, </tr>, </li>, </h1>..</h6>
                var isBreak = false
                if matchesCI(at: i + 1, brTag) {
                    let after = i + 1 + brTag.count
                    if after == tagEnd || scalars[after].value == 32 || scalars[after].value == 47 || scalars[after].value == 9 || scalars[after].value == 10 || scalars[after].value == 13 {
                        isBreak = true
                    }
                } else if i + 1 < tagEnd, scalars[i + 1].value == 47 {
                    for bt in breakEndTags where matchesCI(at: i + 2, bt) {
                        let after = i + 2 + bt.count
                        if after == tagEnd || scalars[after].value == 32 || scalars[after].value == 9 || scalars[after].value == 10 || scalars[after].value == 13 {
                            isBreak = true
                            break
                        }
                    }
                }
                appendVisible(isBreak ? "\n" : " ")
                i = tagEnd + 1
                continue
            }
            if v == 38 { // '&' entity decoding (single-pass, never double-unescapes)
                var j = i + 1
                let limit = min(count, i + 12)
                while j < limit && scalars[j].value != 59 && scalars[j].value != 38 && scalars[j].value != 60 && scalars[j].value != 32 {
                    j += 1
                }
                if j < limit && scalars[j].value == 59 && j > i + 1 {
                    let entity = String(String.UnicodeScalarView(scalars[(i + 1)..<j]))
                    if let decoded = decodeEntity(entity) {
                        for ch in decoded { appendVisible(ch) }
                        i = j + 1
                        continue
                    }
                }
            }
            appendVisible(Character(scalars[i]))
            i += 1
        }
        return out
    }
}

/// Hands one answer to one waiting caller: the first `finish` wins, later ones are ignored.
final class OneShotBox<T: Sendable>: @unchecked Sendable {
    private enum State {
        case idle
        case waiting(CheckedContinuation<T, Never>)
        case finished(T)
        case consumed
    }

    private let lock = NSLock()
    private var state: State = .idle
    private var rpcTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<T, Never>) {
        lock.lock()
        switch state {
        case .idle:
            state = .waiting(continuation)
            lock.unlock()
        case .finished(let value):
            state = .consumed
            lock.unlock()
            continuation.resume(returning: value)
        case .waiting, .consumed:
            lock.unlock()
        }
    }

    func setTasks(rpc: Task<Void, Never>, timeout: Task<Void, Never>) {
        lock.lock()
        switch state {
        case .finished, .consumed:
            lock.unlock()
            rpc.cancel()
            timeout.cancel()
        case .idle, .waiting:
            self.rpcTask = rpc
            self.timeoutTask = timeout
            lock.unlock()
        }
    }

    func finish(_ value: T) {
        lock.lock()
        let cont: CheckedContinuation<T, Never>?
        switch state {
        case .idle:
            state = .finished(value)
            cont = nil
        case .waiting(let c):
            state = .consumed
            cont = c
        case .finished, .consumed:
            lock.unlock()
            return
        }
        let rpc = rpcTask
        let timeout = timeoutTask
        rpcTask = nil
        timeoutTask = nil
        lock.unlock()
        rpc?.cancel()
        timeout?.cancel()
        cont?.resume(returning: value)
    }
}
