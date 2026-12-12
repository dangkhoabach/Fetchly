import Darwin
import Foundation

/// The app's end of the browser channel: a Unix domain socket that the
/// native host connects to, one connection for each host process. Only
/// processes of the same user get in, and the socket file is readable by
/// that user alone. Messages on one connection are answered in order.
public final class BrowserBridgeServer: @unchecked Sendable {
    /// Who sent a command: the host's process id, from which the browser
    /// that started it can be found.
    public struct Peer: Sendable {
        public var pid: pid_t
    }

    public typealias Handler = @Sendable (BrowserCommand, Peer) async -> BrowserReply

    public enum Failure: Error {
        case pathTooLong
        case socket(Int32)
    }

    private let path: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "Fetchly.BrowserBridgeServer")
    private var listener: DispatchSourceRead?
    private var connections: [Int32: DispatchSourceRead] = [:]

    public init(path: String, handler: @escaping Handler) {
        self.path = path
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw Failure.pathTooLong }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: path.utf8)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        // A socket file left by an earlier run would make bind fail.
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        // Made 0600 before listen: until then every connection is refused, so
        // it is never open to anyone else. Not through umask, which is
        // process-wide and would strip the folders other threads create.
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            let error = errno
            close(fd)
            throw Failure.socket(error)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptAll(fd) }
        source.setCancelHandler { close(fd) }
        queue.sync { listener = source }
        source.resume()
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for source in connections.values { source.cancel() }
            connections = [:]
        }
        unlink(path)
    }

    // MARK: - Connections (on `queue`)

    private func acceptAll(_ listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
                close(fd)
                continue
            }
            var pid: pid_t = 0
            var length = socklen_t(MemoryLayout<pid_t>.size)
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length)
            // A host that quits mid-reply must not take the app with it.
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            open(fd, peer: Peer(pid: pid))
        }
    }

    private func open(_ fd: Int32, peer: Peer) {
        let (messages, continuation) = AsyncStream.makeStream(of: Data.self)
        var reader = BrowserFrames.Reader()
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 16_384)
            let count = read(fd, &buffer, buffer.count)
            guard count > 0, let frames = try? reader.append(Data(buffer[0..<count])) else {
                self?.connections[fd]?.cancel()
                self?.connections[fd] = nil
                return
            }
            for frame in frames { continuation.yield(frame) }
        }
        source.setCancelHandler {
            continuation.finish()
            close(fd)
        }
        connections[fd] = source
        source.resume()

        let handler = handler
        Task { [weak self] in
            for await message in messages {
                let reply = if let command = BrowserProtocol.command(from: message) {
                    await handler(command, peer)
                } else {
                    BrowserReply.failure(.invalid)
                }
                guard let server = self else { return }
                server.queue.async {
                    // Gone already: the host quit, nothing to answer.
                    guard server.connections[fd] != nil else { return }
                    Self.write(BrowserFrames.encode(BrowserProtocol.encode(reply)), to: fd)
                }
            }
        }
    }

    private static func write(_ data: Data, to fd: Int32) {
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EINTR {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: - Which browser

    /// The app the host was started by: the browser, since a native host is
    /// a child of the browser process.
    public static func parentApp(of pid: pid_t) -> URL? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(parent, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        // The outermost bundle: a browser may start hosts from a helper app
        // nested inside its own.
        var url = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))
        var app: URL?
        while url.path != "/" {
            if url.pathExtension == "app" { app = url }
            url.deleteLastPathComponent()
        }
        return app
    }
}
