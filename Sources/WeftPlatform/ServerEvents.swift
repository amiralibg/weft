import AppKit
import Foundation
import SkyLightShim
import WeftCore

/// Window events straight from the WindowServer.
///
/// Accessibility reports a window only through its app: once the app has
/// accepted weft's request, and once it gets round to answering. The server
/// reports every app's windows to any connection that asks, with the desktop,
/// whatever the app is doing (spikes/wsevents.swift, S13). `joined` and `left`
/// come for every window; `orderedIn` and `orderedOut` only for the windows
/// passed to `watch`.
///
/// One per process, like the callback it wraps: that carries no usable
/// context across registrations, so a process-wide sink forwards.
public final class ServerEventSource: @unchecked Sendable {
    public init() {}

    private let lock = NSLock()
    private var watched: Set<WindowID> = []
    private var registered = false

    /// Register on the main thread: the server's port is served by the main
    /// run loop, and so is `handler`. False when this macOS refused.
    @discardableResult
    public func start(_ handler: @escaping @Sendable (ServerEvent) -> Void) -> Bool {
        serverSink.withLock { $0 = handler }
        let cid = WorldReader.cid
        let ok = Kind.allCases.allSatisfy { SLSRegisterConnectionNotifyProc(cid, serverCallback, $0.rawValue, nil) == 0 }
        lock.withLock { registered = ok }
        return ok
    }

    public func stop() {
        serverSink.withLock { $0 = nil }
        lock.withLock { registered = false }
    }

    /// Ask to hear these windows ordered in and out. The request replaces the
    /// one before it, so it always names every window; repeating the same set
    /// costs nothing.
    public func watch(_ wids: Set<WindowID>) {
        let go = lock.withLock { () -> Bool in
            guard registered, wids != watched else { return false }
            watched = wids
            return true
        }
        if go { request(wids) }
    }

    /// Add one window without waiting for the next sweep to name it.
    public func watch(also wid: WindowID) {
        let all = lock.withLock { () -> Set<WindowID>? in
            guard registered, watched.insert(wid).inserted else { return nil }
            return watched
        }
        if let all { request(all) }
    }

    private func request(_ wids: Set<WindowID>) {
        guard !wids.isEmpty else { return }
        let list = Array(wids)
        _ = SLSRequestNotificationsForWindows(WorldReader.cid, list, Int32(list.count))
    }

    fileprivate static let movedType = Kind.moved.rawValue

    fileprivate enum Kind: UInt32, CaseIterable {
        case moved = 806
        case orderedIn = 815
        case orderedOut = 816
        case joinedDesktop = 1325
        case leftDesktop = 1326
    }

    /// The payloads: a window id, or a desktop id then a window id. Anything
    /// shorter is not what it says it is.
    static func decode(type: UInt32, bytes: UnsafeRawBufferPointer) -> ServerEvent? {
        guard let kind = Kind(rawValue: type) else { return nil }
        switch kind {
        case .orderedIn, .orderedOut, .moved:
            guard bytes.count >= 4 else { return nil }
            let wid = bytes.loadUnaligned(as: UInt32.self)
            guard wid != 0 else { return nil }
            return kind == .moved ? .moved(wid) : kind == .orderedIn ? .orderedIn(wid) : .orderedOut(wid)
        case .joinedDesktop, .leftDesktop:
            guard bytes.count >= 12 else { return nil }
            let desktop = bytes.loadUnaligned(as: UInt64.self)
            let wid = bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
            guard wid != 0 else { return nil }
            return kind == .joinedDesktop ? .joined(wid, desktop: desktop) : .left(wid, desktop: desktop)
        }
    }
}

private final class ServerSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (ServerEvent) -> Void)?
    func withLock<T>(_ body: (inout (@Sendable (ServerEvent) -> Void)?) -> T) -> T { lock.withLock { body(&handler) } }
}

private let serverSink = ServerSink()

private func serverCallback(
    _ type: UInt32, _ data: UnsafeMutableRawPointer?, _ length: Int, _ context: UnsafeMutableRawPointer?, _ cid: Int32
) {
    // Every step of every glide is a move; none of those is worth passing on.
    if type == ServerEventSource.movedType, NSEvent.pressedMouseButtons & 1 == 0 { return }
    guard let data, length > 0,
          let event = ServerEventSource.decode(type: type, bytes: UnsafeRawBufferPointer(start: data, count: length))
    else { return }
    serverSink.withLock { $0 }?(event)
}
