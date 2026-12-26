import Darwin
import Foundation
import Network
import Security

/// A second way to reach a site when the Mac's own DNS can't find its name.
///
/// Some download buttons go through a short-link host (for example Wispr Flow's `onelink.me`
/// address). If the network's DNS doesn't answer for that host, WebKit shows "hostname could not be
/// found" before the download even starts. This helper asks a public DNS resolver for the address,
/// then makes the same request with the real site name for TLS. Redirects are followed here, so a
/// short link lands on the site's real page. Files are streamed straight to Downloads.
///
/// Only the name of the site goes to the public resolver — the same information the normal DNS
/// lookup would have sent to the network's resolver. No page contents are uploaded.
enum BrowserRescueOutcome {
    case redirect(URL)
    case page(Data, String, URL)
    case file
    case app(URL)
    case failed(String)
}

private enum RescueError: LocalizedError {
    case badAddress
    case badResponse
    case tooManyRedirects
    case tooLarge

    var errorDescription: String? {
        switch self {
        case .badAddress: return "The site didn't give an internet address."
        case .badResponse: return "The site sent an answer Frequency couldn't read."
        case .tooManyRedirects: return "The link kept moving to another address."
        case .tooLarge: return "The page is too large to open this way."
        }
    }
}

private struct HTTPHead {
    let status: Int
    let headers: [String: String]
}

private struct FetchReply {
    let url: URL
    let head: HTTPHead
    let body: Data?
    let bodyFile: URL?
}

private enum BodyMode: Equatable {
    case memory(Int)
    case automatic
}

@MainActor
final class BrowserNetworkRescue {
    static let shared = BrowserNetworkRescue()

    private var addresses: [String: ([String], Date)] = [:]

    /// Called only when WebKit says it can't find the host. Everything else keeps its old path.
    func rescue(_ url: URL) async -> BrowserRescueOutcome {
        guard let host = url.host, Self.canRescue(host),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return .failed("That address can't be opened this way. Check it and try again.")
        }
        do {
            let final = try await fetchChain(url)
            if Self.isRedirect(final.head.status),
               let location = final.head.headers["location"],
               let next = URL(string: location, relativeTo: final.url)?.absoluteURL {
                if let nextScheme = next.scheme?.lowercased(), !["http", "https"].contains(nextScheme) {
                    AppLog.write("browser download: a second lookup found an app link")
                    return .app(next)
                }
                AppLog.write("browser download: a second lookup followed a short link")
                return .redirect(next)
            }
            guard (200..<300).contains(final.head.status) else {
                return .failed("That site answered with an error (\(final.head.status)). Press Reload to try again.")
            }
            if let file = final.bodyFile {
                let name = Self.fileName(headers: final.head.headers, url: final.url)
                let dir = try BrowserDownloads.downloadDirectory()
                let saved = BrowserDownloads.availableFile(named: name, in: dir)
                try FileManager.default.moveItem(at: file, to: saved)
                BrowserDownloads.shared.noteSavedExternally(saved, name: name)
                AppLog.write("browser download: saved 1 file after a second lookup")
                return .file
            }
            let type = final.head.headers["content-type"]?.components(separatedBy: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let mime = type?.isEmpty == false ? type! : "text/html"
            // Short-link services often answer with a small HTML page whose script does the final
            // redirect. Follow that address here rather than depending on a WebKit page load from a
            // host the network can't resolve.
            if let body = final.body, let target = Self.pageRedirect(in: body),
               let next = URL(string: target, relativeTo: final.url)?.absoluteURL,
               let scheme = next.scheme?.lowercased(), !scheme.isEmpty {
                if ["http", "https"].contains(scheme) {
                    AppLog.write("browser download: a second lookup followed a page redirect")
                    return .redirect(next)
                }
                if !["http", "https", "javascript", "data", "blob", "about", "file"].contains(scheme) {
                    AppLog.write("browser download: a second lookup found an app link")
                    return .app(next)
                }
            }
            return .page(final.body ?? Data(), mime, final.url)
        } catch {
            AppLog.write("browser download: second lookup failed for \(host) (\(error.localizedDescription))")
            return .failed("Frequency couldn't reach \(host) a second way. Check your internet, then press Reload.")
        }
    }

    /// Follow short links one hop at a time so each new host gets its own lookup.
    private func fetchChain(_ start: URL) async throws -> FetchReply {
        var current = start
        for _ in 0..<8 {
            let reply = try await fetchAtCurrentAddress(current)
            if Self.isRedirect(reply.head.status),
               let location = reply.head.headers["location"],
               let next = URL(string: location, relativeTo: current)?.absoluteURL,
               let scheme = next.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                current = next
                continue
            }
            return reply
        }
        throw RescueError.tooManyRedirects
    }

    private func fetchAtCurrentAddress(_ url: URL) async throws -> FetchReply {
        guard let host = url.host, let scheme = url.scheme?.lowercased() else { throw RescueError.badAddress }
        let found = try await addresses(for: host)
        guard !found.isEmpty else { throw RescueError.badAddress }
        var last: Error?
        for ip in found {
            do {
                return try await get(url, ip: ip, tlsName: scheme == "https" ? host : nil,
                                     headers: [:], mode: .automatic)
            } catch {
                last = error
            }
        }
        throw last ?? RescueError.badResponse
    }

    /// Public DNS-over-HTTPS. The lookup goes to a fixed address with the resolver's real name for
    /// TLS, so a broken network resolver can't stop this lookup either.
    private func addresses(for host: String) async throws -> [String] {
        if let cached = addresses[host], cached.1 > Date() { return cached.0 }
        let name = host.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? host
        var found: [String] = []
        for type in ["A", "AAAA"] {
            guard let url = URL(string: "https://cloudflare-dns.com/dns-query?name=\(name)&type=\(type)") else { continue }
            do {
                let reply = try await get(url, ip: "1.1.1.1", tlsName: "cloudflare-dns.com",
                                          headers: ["Accept": "application/dns-json"],
                                          mode: .memory(1_000_000))
                guard let body = reply.body,
                      let json = try? Self.dnsDecoder.decode(DNSAnswer.self, from: body) else { continue }
                found += json.Answer?.compactMap { $0.data } ?? []
            } catch {
                AppLog.write("browser download: public DNS \(type) lookup failed (\(error.localizedDescription))")
            }
        }
        guard !found.isEmpty else { throw RescueError.badAddress }
        addresses[host] = (found, Date().addingTimeInterval(60))
        AppLog.write("browser download: public DNS found \(found.count) address(es) for \(host)")
        return found
    }

    private func get(_ url: URL, ip: String, tlsName: String?, headers: [String: String],
                     mode: BodyMode) async throws -> FetchReply {
        let secure = tlsName != nil
        let port = url.port ?? (secure ? 443 : 80)
        let parameters = NWParameters()
        parameters.defaultProtocolStack.transportProtocol = NWProtocolTCP.Options()
        if let tlsName {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, tlsName)
            parameters.defaultProtocolStack.applicationProtocols.insert(tls, at: 0)
        }
        let connection = NWConnection(host: NWEndpoint.Host(ip),
                                      port: NWEndpoint.Port(integerLiteral: UInt16(port)),
                                      using: parameters)
        let watchdog = DispatchWorkItem { connection.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: watchdog)
        defer {
            watchdog.cancel()
            connection.cancel()
        }
        connection.start(queue: .global())

        var path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { path += "?" + query }
        var fields = ["Host": Self.hostHeader(url, port: port),
                      "User-Agent": SafariIdentity.userAgent,
                      "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
                      "Accept-Language": "en-US,en;q=0.9",
                      "Connection": "close"]
        for (key, value) in headers { fields[key] = value }
        let request = (["GET \(path) HTTP/1.1"] + fields.map { "\($0.key): \($0.value)" })
            .joined(separator: "\r\n") + "\r\n\r\n"
        try await send(request.data(using: .utf8)!, on: connection)

        let collector = HeaderCollector()
        var head: HTTPHead?
        var sink: BodySink?
        var memory = Data()
        var tempFile: URL?
        var fileHandle: FileHandle?
        defer { try? fileHandle?.close() }
        var reachedEnd = false

        while !reachedEnd {
            let piece = try await receive(on: connection)
            if let data = piece.0 { collector.add(data) }
            reachedEnd = piece.1

            if head == nil, let raw = collector.headers {
                let parsed = try Self.parseHead(raw)
                head = parsed
                // A redirect's body is never needed. Close now instead of waiting for a page that
                // may never arrive.
                if Self.isRedirect(parsed.status) { break }
                let save = mode == .automatic && (200..<300).contains(parsed.status) && Self.isFile(parsed, url: url)
                let chunked = (parsed.headers["transfer-encoding"] ?? "").lowercased().contains("chunked")
                if save {
                    let temp = FileManager.default.temporaryDirectory
                        .appendingPathComponent("frequency-rescue-\(UUID().uuidString)", isDirectory: false)
                    FileManager.default.createFile(atPath: temp.path, contents: nil)
                    tempFile = temp
                    let handle = try FileHandle(forWritingTo: temp)
                    fileHandle = handle
                    sink = BodySink(chunked: chunked) { data in try handle.write(contentsOf: data) }
                } else {
                    let limit = switch mode { case .memory(let value): value; case .automatic: 12_000_000 }
                    sink = BodySink(chunked: chunked) { data in
                        guard memory.count + data.count <= limit else { throw RescueError.tooLarge }
                        memory.append(data)
                    }
                }
                if !collector.rest.isEmpty { try sink?.feed(collector.rest) }
            } else if let data = piece.0, let sink {
                try sink.feed(data)
            }
        }
        guard let head else { throw RescueError.badResponse }
        return FetchReply(url: url, head: head, body: tempFile == nil ? memory : nil, bodyFile: tempFile)
    }

    private func send(_ data: Data, on connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            })
        }
    }

    private func receive(on connection: NWConnection) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<(Data?, Bool), Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, complete, error in
                if let error { done.resume(throwing: error) } else { done.resume(returning: (data, complete)) }
            }
        }
    }

    private static func isRedirect(_ status: Int) -> Bool { [301, 302, 303, 307, 308].contains(status) }

    private static func parseHead(_ data: Data) throws -> HTTPHead {
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard !lines.isEmpty else { throw RescueError.badResponse }
        let first = lines.removeFirst().split(separator: " ", maxSplits: 2)
        guard first.count >= 2, let status = Int(first[1]) else { throw RescueError.badResponse }
        var headers: [String: String] = [:]
        for line in lines {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 {
                headers[String(pair[0]).lowercased()] = String(pair[1]).trimmingCharacters(in: .whitespaces)
            }
        }
        return HTTPHead(status: status, headers: headers)
    }

    private static func hostHeader(_ url: URL, port: Int) -> String {
        guard let host = url.host else { return "" }
        let defaultPort = url.scheme?.lowercased() == "http" ? 80 : 443
        return port == defaultPort ? host : "\(host):\(port)"
    }

    private static func isFile(_ head: HTTPHead, url: URL) -> Bool {
        let disposition = head.headers["content-disposition"]?.lowercased() ?? ""
        if disposition.contains("attachment") { return true }
        let type = head.headers["content-type"]?.lowercased() ?? ""
        if type.isEmpty {
            let binary = ["dmg", "pkg", "zip", "tar", "gz", "rar", "7z", "exe", "msi", "mp4", "mov", "pdf", "bin"]
            return binary.contains(url.pathExtension.lowercased())
        }
        let page = ["text/html", "text/plain", "application/xhtml+xml", "application/json",
                    "text/css", "text/javascript", "application/javascript"]
        return !page.contains(where: { type.contains($0) })
    }

    private static let dnsDecoder = JSONDecoder()
    private static let filenameUTF8RE = try! NSRegularExpression(pattern: #"filename\*=UTF-8''([^;]+)"#, options: [.caseInsensitive])
    private static let filenamePlainRE = try! NSRegularExpression(pattern: #"filename="?([^";]+)"?"#, options: [.caseInsensitive])
    private static let redirectRegexes: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"mac_redirect\s*=\s*['"]([^'"]+)['"]"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"window\.location\.replace\s*\(\s*['"]([^'"]+)['"]"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"window\.location(?:\.href)?\s*=\s*['"]([^'"]+)['"]"#, options: [.caseInsensitive]),
        try! NSRegularExpression(pattern: #"http-equiv=['"]refresh['"][^>]+content=['"][^;]*;\s*url=([^'"]+)['"]"#, options: [.caseInsensitive]),
    ]

    private static func fileName(headers: [String: String], url: URL) -> String {
        if let disposition = headers["content-disposition"] {
            if let match = Self.firstCapture(Self.filenameUTF8RE, in: disposition),
               let decoded = match.removingPercentEncoding {
                return Self.cleanName(decoded)
            }
            if let match = Self.firstCapture(Self.filenamePlainRE, in: disposition) {
                return Self.cleanName(match)
            }
        }
        return Self.cleanName(url.lastPathComponent)
    }

    private static func cleanName(_ value: String) -> String {
        let leaf = (value.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).lastPathComponent
        return leaf.isEmpty || leaf == "/" ? "download" : leaf
    }

    /// Reads the address out of the small HTML pages short links use to redirect. Handles plain
    /// JavaScript redirects, AppsFlyer's `mac_redirect`, and meta-refresh pages.
    private static func pageRedirect(in body: Data) -> String? {
        let html = String(data: body, encoding: .utf8) ?? String(decoding: body, as: UTF8.self)
        for regex in Self.redirectRegexes {
            guard let match = firstCapture(regex, in: html) else { continue }
            let decoded = match.replacingOccurrences(of: #"\u003D"#, with: "=")
                .replacingOccurrences(of: #"\u0026"#, with: "&")
                .replacingOccurrences(of: #"\u003A"#, with: ":")
                .replacingOccurrences(of: #"\/"#, with: "/")
                .replacingOccurrences(of: "&amp;", with: "&")
            if let url = URL(string: decoded), let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
                return decoded
            }
        }
        return nil
    }

    private static func firstCapture(_ regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              match.numberOfRanges > 1,
              let r = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func canRescue(_ host: String) -> Bool {
        let lower = host.lowercased()
        if ["localhost", "0.0.0.0", "127.0.0.1", "::1"].contains(lower) { return false }
        if lower.hasSuffix(".local") { return false }
        var IPv4 = in_addr()
        var IPv6 = in6_addr()
        let isLiteral = lower.withCString { pointer in
            inet_pton(AF_INET, pointer, &IPv4) == 1 || inet_pton(AF_INET6, pointer, &IPv6) == 1
        }
        return !isLiteral
    }

    private struct DNSAnswer: Decodable {
        let Answer: [Record]?
        struct Record: Decodable { let data: String }
    }
}

/// Collects the HTTP headers even when they arrive across several network reads.
private final class HeaderCollector {
    private static let separator = Data("\r\n\r\n".utf8)
    private var buffer = Data()
    private(set) var headers: Data?
    private(set) var rest = Data()

    func add(_ chunk: Data) {
        guard headers == nil, buffer.count < 64 * 1024 else { return }
        buffer.append(chunk)
        guard let found = buffer.range(of: Self.separator) else { return }
        headers = Data(buffer[..<found.lowerBound])
        rest = Data(buffer[found.upperBound...])
        buffer.removeAll(keepingCapacity: false)
    }
}

/// Turns HTTP chunked bodies into plain bytes as they arrive, so files are never held in memory.
private final class ChunkedDecoder {
    private enum State { case size, body, separator, done }
    private var state: State = .size
    private var remaining = 0
    private var separatorLeft = 0
    private var line = Data()

    func feed(_ chunk: Data, emit: (Data) throws -> Void) throws {
        var data = chunk
        while !data.isEmpty {
            switch state {
            case .size:
                let byte = data.removeFirst()
                line.append(byte)
                if byte == 0x0A {
                    let text = String(decoding: line, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    line.removeAll(keepingCapacity: true)
                    let hex = text.split(separator: ";").first.map(String.init)?
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    remaining = Int(hex, radix: 16) ?? 0
                    state = remaining == 0 ? .done : .body
                }
            case .body:
                let count = min(remaining, data.count)
                if count > 0 {
                    try emit(Data(data.prefix(count)))
                    data.removeSubrange(..<data.index(data.startIndex, offsetBy: count))
                    remaining -= count
                }
                if remaining == 0 { state = .separator; separatorLeft = 2 }
            case .separator:
                let count = min(separatorLeft, data.count)
                data.removeSubrange(..<data.index(data.startIndex, offsetBy: count))
                separatorLeft -= count
                if separatorLeft == 0 { state = .size }
            case .done:
                return
            }
        }
    }
}

private struct BodySink {
    let decoder: ChunkedDecoder?
    let write: (Data) throws -> Void

    init(chunked: Bool, write: @escaping (Data) throws -> Void) {
        self.decoder = chunked ? ChunkedDecoder() : nil
        self.write = write
    }

    func feed(_ data: Data) throws {
        if let decoder { try decoder.feed(data, emit: write) } else { try write(data) }
    }
}
