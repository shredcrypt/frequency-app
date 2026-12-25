import Foundation

final class StreamPlayerServiceDelegate: NSObject, NSXPCListenerDelegate {
    let engine = StreamEngine()
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: StreamPlayerServiceProtocol.self)
        c.remoteObjectInterface = streamPlayerClientInterface()
        c.exportedObject = engine
        engine.connection = c
        // The app went away (closed the player, quit or crashed): end this process.
        c.invalidationHandler = { exit(0) }
        c.interruptionHandler = { exit(0) }
        c.resume()
        return true
    }
}

let delegate = StreamPlayerServiceDelegate()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
