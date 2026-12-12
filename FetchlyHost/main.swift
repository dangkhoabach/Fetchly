import Darwin
import Foundation

// Fetchly's native messaging host. A browser starts it for the Fetchly
// extension, from the app's Contents/Helpers. It passes the extension's
// messages to the app over a Unix socket and the app's answers back,
// unchanged. The only thing it reads itself is whether the first message
// may open the app: a download the browser hands over must not, since the
// browser keeps it when the app isn't running.

signal(SIGPIPE, SIG_IGN)

let appURL = Bundle.main.executableURL!.resolvingSymlinksInPath()
    .deletingLastPathComponent() // Helpers
    .deletingLastPathComponent() // Contents
    .deletingLastPathComponent()
let bundleID = Bundle(url: appURL)?.bundleIdentifier ?? "com.dangkhoabach.dkb-downloader"
let socketPath = SharedLocations.hostSocketPath(bundleID: bundleID)

/// Reads exactly `count` bytes; nil at the end of the input.
func read(_ fd: Int32, count: Int) -> Data? {
    var data = Data(count: count)
    var offset = 0
    while offset < count {
        let read = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + offset, count - offset) }
        if read > 0 {
            offset += read
        } else if read < 0, errno == EINTR {
            continue
        } else {
            return nil
        }
    }
    return data
}

/// One message with its length in front, as it came.
func readFrame(_ fd: Int32) -> Data? {
    guard let header = read(fd, count: 4) else { return nil }
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
    // Native messaging caps a message to the browser at 1 MB.
    guard length <= 1 << 20, let body = read(fd, count: length) else { return nil }
    return header + body
}

func write(_ data: Data, to fd: Int32) -> Bool {
    data.withUnsafeBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
            if written > 0 {
                offset += written
            } else if written < 0, errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}

func connectToApp() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: socketPath.utf8.prefix($0.count - 1)) }
    let result = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    guard result == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func reply(_ json: String) -> Data {
    let body = Data(json.utf8)
    var length = UInt32(body.count).littleEndian
    return Data(bytes: &length, count: 4) + body
}

guard let first = readFrame(STDIN_FILENO) else { exit(0) }
let message = try? JSONSerialization.jsonObject(with: first.dropFirst(4)) as? [String: Any]
var app = connectToApp()
if app == nil, message?["launch"] as? Bool == true {
    // In the background, so the browser keeps the focus.
    var arguments = ["-g", appURL.path]
    #if DEBUG
    // A development build's own data folder: LaunchServices starts the app
    // without the host's environment.
    if let dataDir = ProcessInfo.processInfo.environment["FETCHLY_DATA_DIR"], !dataDir.isEmpty {
        arguments = ["--env", "FETCHLY_DATA_DIR=\(dataDir)"] + arguments
    }
    #endif
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = arguments
    try? open.run()
    let giveUp = Date().addingTimeInterval(20)
    while app == nil, Date() < giveUp {
        usleep(100_000)
        app = connectToApp()
    }
}
guard let app else {
    _ = write(reply(#"{"v":1,"ok":false,"error":"notRunning"}"#), to: STDOUT_FILENO)
    exit(0)
}

// Every message gets one answer. The host ends when the browser has closed
// its side and has every answer, or when the app goes away.
final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = 0
    private var inputClosed = false

    func sent() { lock.withLock { waiting += 1 } }

    func answered() {
        lock.withLock {
            waiting -= 1
            if inputClosed, waiting <= 0 { exit(0) }
        }
    }

    func inputEnded() {
        lock.withLock {
            inputClosed = true
            if waiting <= 0 { exit(0) }
        }
    }
}

let answers = Answers()
answers.sent()
_ = write(first, to: app)

Thread.detachNewThread {
    while let frame = readFrame(STDIN_FILENO) {
        answers.sent()
        guard write(frame, to: app) else { exit(0) }
    }
    answers.inputEnded()
}

while let frame = readFrame(app) {
    guard write(frame, to: STDOUT_FILENO) else { exit(0) }
    answers.answered()
}
exit(0)
