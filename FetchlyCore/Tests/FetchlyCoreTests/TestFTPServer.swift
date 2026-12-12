import Foundation
import Network

/// A small FTP server on the loopback interface for the FTP tests: passive
/// mode only, enough commands for libcurl to sign in, ask a file's size and
/// date, and download it from an offset. Every command is recorded.
final class TestFTPServer: @unchecked Sendable {
    struct Behavior: Sendable {
        /// Nil lets anyone in, as anonymous servers do.
        var login: (user: String, password: String)?
        /// Bytes per second for each download; nil is as fast as possible.
        var bytesPerSecond: Int?
        /// The first `cutAfter.count` downloads stop after that many bytes.
        var cutAfter: [Int] = []
        /// What MDTM answers; changing it simulates a new file.
        var modified = "20261209100000"
    }

    private let files: [String: Data]
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-ftp-server")
    private let lock = NSLock()
    private var behavior: Behavior
    private var commands: [String] = []
    private var downloads = 0
    private var connections: [NWConnection] = []
    private var dataListeners: [NWListener] = []
    private(set) var port: UInt16 = 0

    /// `files` by their path, such as "/pub/a.bin".
    init(files: [String: Data], behavior: Behavior = Behavior()) throws {
        self.files = files
        self.behavior = behavior
        listener = try NWListener(using: Self.loopback(), on: .any)
        port = Self.start(listener, queue: queue) { [weak self] connection in self?.accept(connection) }
    }

    deinit {
        stop()
    }

    func stop() {
        listener.cancel()
        lock.withLock {
            connections.forEach { $0.cancel() }
            dataListeners.forEach { $0.cancel() }
        }
    }

    func update(_ change: (inout Behavior) -> Void) {
        lock.withLock { change(&behavior) }
    }

    var recorded: [String] {
        lock.withLock { commands }
    }

    private static func loopback() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        parameters.allowLocalEndpointReuse = true
        return parameters
    }

    private static func start(_ listener: NWListener, queue: DispatchQueue, accept: @escaping @Sendable (NWConnection) -> Void) -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
            if case .failed = state { ready.signal() }
        }
        listener.newConnectionHandler = accept
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        return listener.port?.rawValue ?? 0
    }

    // MARK: - Control connection

    /// One client's state.
    private final class Session: @unchecked Sendable {
        let control: NWConnection
        var user: String?
        var signedIn = false
        var offset = 0
        var dataListener: NWListener?
        var dataConnection: NWConnection?
        /// A RETR waiting for its data connection.
        var pending: Data?

        init(control: NWConnection) {
            self.control = control
        }
    }

    private func accept(_ connection: NWConnection) {
        lock.withLock { connections.append(connection) }
        let session = Session(control: connection)
        connection.start(queue: queue)
        reply(session, "220 Test server ready")
        read(session, buffer: Data())
    }

    private func read(_ session: Session, buffer: Data) {
        session.control.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            while let end = buffer.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                buffer.removeSubrange(..<end.upperBound)
                self.handle(line, in: session)
            }
            if error == nil, !isComplete {
                self.read(session, buffer: buffer)
            } else {
                session.control.cancel()
            }
        }
    }

    private func reply(_ session: Session, _ text: String) {
        session.control.send(content: Data((text + "\r\n").utf8), completion: .contentProcessed { _ in })
    }

    private func handle(_ line: String, in session: Session) {
        let parts = line.split(separator: " ", maxSplits: 1)
        let command = parts.first.map { $0.uppercased() } ?? ""
        let argument = parts.count > 1 ? String(parts[1]) : ""
        let behavior = lock.withLock {
            commands.append(command == "PASS" ? "PASS ***" : line)
            return self.behavior
        }
        switch command {
        case "USER":
            session.user = argument
            reply(session, "331 Password required")
        case "PASS":
            if let login = behavior.login, login.user != session.user || login.password != argument {
                reply(session, "530 Login incorrect")
            } else {
                session.signedIn = true
                reply(session, "230 Signed in")
            }
        case _ where !session.signedIn:
            reply(session, "530 Please sign in with USER and PASS")
        case "PWD":
            reply(session, "257 \"/\" is the current directory")
        case "CWD":
            reply(session, "250 OK")
        case "TYPE":
            reply(session, "200 Type set")
        case "SIZE":
            if let file = files[path(argument)] {
                reply(session, "213 \(file.count)")
            } else {
                reply(session, "550 No such file")
            }
        case "MDTM":
            if files[path(argument)] != nil {
                reply(session, "213 \(behavior.modified)")
            } else {
                reply(session, "550 No such file")
            }
        case "REST":
            session.offset = Int(argument) ?? 0
            reply(session, "350 Restarting at \(session.offset)")
        case "EPSV":
            openDataListener(for: session)
        case "RETR":
            guard let file = files[path(argument)] else {
                reply(session, "550 No such file")
                return
            }
            reply(session, "150 Opening data connection")
            session.pending = file.subdata(in: min(session.offset, file.count)..<file.count)
            session.offset = 0
            sendPending(session)
        case "QUIT":
            reply(session, "221 Bye")
            session.control.cancel()
        default:
            reply(session, "502 Not implemented")
        }
    }

    /// curl changes into each folder of the path, then asks for the name
    /// alone; the test server finds the file by its name.
    private func path(_ name: String) -> String {
        if name.hasPrefix("/") { return name }
        let match = files.keys.first { $0.hasSuffix("/" + name) }
        return match ?? "/" + name
    }

    // MARK: - Data connection

    private func openDataListener(for session: Session) {
        guard let listener = try? NWListener(using: Self.loopback(), on: .any) else {
            reply(session, "425 Can't open data connection")
            return
        }
        lock.withLock { dataListeners.append(listener) }
        session.dataListener = listener
        listener.stateUpdateHandler = { [weak self] state in
            guard case .ready = state, let port = listener.port?.rawValue else { return }
            self?.reply(session, "229 Entering Extended Passive Mode (|||\(port)|)")
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.lock.withLock { self.connections.append(connection) }
            connection.start(queue: self.queue)
            session.dataConnection = connection
            listener.cancel()
            self.sendPending(session)
        }
        listener.start(queue: queue)
    }

    private func sendPending(_ session: Session) {
        guard let data = session.pending, let connection = session.dataConnection else { return }
        session.pending = nil
        session.dataConnection = nil
        let (rate, cut): (Int?, Int?) = lock.withLock {
            defer { downloads += 1 }
            let cut = downloads < behavior.cutAfter.count ? behavior.cutAfter[downloads] : nil
            return (behavior.bytesPerSecond, cut)
        }
        let body = cut.map { data.prefix($0) } ?? data
        sendChunks(Data(body), offset: 0, on: connection, bytesPerSecond: rate) { [weak self] in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
                self?.reply(session, cut == nil ? "226 Transfer complete" : "426 Connection closed; transfer aborted")
            })
        }
    }

    private func sendChunks(
        _ data: Data, offset: Int, on connection: NWConnection, bytesPerSecond: Int?, done: @escaping @Sendable () -> Void
    ) {
        guard offset < data.count, connection.state != .cancelled else {
            done()
            return
        }
        let chunkSize = bytesPerSecond.map { max(1024, $0 / 20) } ?? 256 * 1024
        let end = min(data.count, offset + chunkSize)
        connection.send(content: data.subdata(in: offset..<end), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { return }
            if bytesPerSecond != nil {
                self.queue.asyncAfter(deadline: .now() + 0.05) {
                    self.sendChunks(data, offset: end, on: connection, bytesPerSecond: bytesPerSecond, done: done)
                }
            } else {
                self.sendChunks(data, offset: end, on: connection, bytesPerSecond: bytesPerSecond, done: done)
            }
        })
    }
}
