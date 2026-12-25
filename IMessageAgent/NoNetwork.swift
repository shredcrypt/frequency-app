import Foundation

@_silgen_name("sandbox_init")
private func sandbox_init(_ profile: UnsafePointer<CChar>, _ flags: UInt64,
                          _ errorbuf: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32

/// Irreversibly removes this process's ability to use the network (TCP/UDP and network sockets).
/// Everything else (reading chat.db, Apple Events to Messages, Contacts) keeps working.
/// Called before anything else runs; if it fails, the helper refuses to start.
enum NoNetwork {
    static func lockDown() {
        var err: UnsafeMutablePointer<CChar>?
        let profile = "(version 1)(allow default)(deny network*)"
        if sandbox_init(profile, 0, &err) != 0 {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            FileHandle.standardError.write("IMessageAgent: refusing to run without network lockdown: \(msg)\n".data(using: .utf8)!)
            exit(78)
        }
    }

    /// Self-check: a TCP connect must fail.
    static var isLocked: Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(53).bigEndian
        addr.sin_addr.s_addr = inet_addr("1.1.1.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return rc != 0
    }
}
