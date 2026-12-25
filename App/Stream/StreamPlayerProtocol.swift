import Foundation
import IOSurface

/// The app talks to the video engine process ("StreamPlayer", inside Frequency.app) over XPC.
/// The engine exists only while a video is open; when it exits, macOS reclaims all of its memory.
let streamPlayerServiceName = "local.leanstream.app.player"

@objc protocol StreamPlayerServiceProtocol {
    /// StreamJSON: {volume, muted, overrides, width, height}. Reply: nil or an error message.
    func open(_ config: Data, reply: @escaping (String?) -> Void)
    /// StreamJSON: {url, start, headers}
    func load(_ request: Data)
    func command(_ args: [String], reply: UInt64)
    func setProperty(_ name: String, value: String)
    func resize(width: Int, height: Int)
    func shutdown(reply: @escaping () -> Void)
}

@objc protocol StreamPlayerClientProtocol {
    /// StreamJSON: {type, value?}
    func event(_ json: Data)
    /// StreamJSON snapshot of properties and tracks (sent twice a second and before events).
    func state(_ json: Data)
    /// The drawing surfaces (sent when created/resized); frames then refer to them by index.
    func surfaces(_ list: [IOSurface])
    func frame(_ index: Int)
}

func streamPlayerClientInterface() -> NSXPCInterface {
    let i = NSXPCInterface(with: StreamPlayerClientProtocol.self)
    let classes = NSSet(array: [NSArray.self, IOSurface.self]) as! Set<AnyHashable>
    i.setClasses(classes, for: #selector(StreamPlayerClientProtocol.surfaces(_:)), argumentIndex: 0, ofReply: false)
    return i
}
