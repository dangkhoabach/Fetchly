import CCurlShim
import Foundation

enum FTPError: Error, LocalizedError, Equatable {
    case needsSignIn
    case notFound
    case failed(code: Int32, message: String)

    var errorDescription: String? {
        switch self {
        case .needsSignIn: "The server asks for a user name and password."
        case .notFound: "The file is not on the server."
        case .failed(_, let message): message
        }
    }

    /// Errors a later attempt can get past: the network, the server busy,
    /// a connection cut.
    var isRetryable: Bool {
        guard case .failed(let code, _) = self else { return false }
        // couldn't resolve, couldn't connect, weird server reply, accept
        // failed and timed out, PASV/EPSV replies, can't get host, partial
        // file, timed out, TLS handshake, got nothing, send and receive
        return [6, 7, 8, 10, 12, 13, 14, 15, 18, 28, 35, 52, 55, 56].contains(code)
    }
}

/// FTP and FTPS through libcurl. Each call blocks its thread until the
/// transfer ends, so it runs on its own.
enum FTPClient {
    typealias SignIn = HTTPAuthentication.SignIn

    /// A connection kept between calls, so the download that follows the
    /// size check doesn't sign in again. One call at a time.
    final class Connection: @unchecked Sendable {
        fileprivate let handle: OpaquePointer

        init() throws {
            guard let handle = fc_open() else { throw FTPError.failed(code: 2, message: "libcurl could not start") }
            self.handle = handle
        }

        deinit {
            fc_close(handle)
        }
    }

    struct Info: Equatable {
        var size: Int64?
        var modified: Date?
    }

    /// libcurl blocks until the transfer ends, so it gets a thread of its
    /// own rather than one of the few the tasks share.
    static func onOwnThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                continuation.resume(with: Result { try body() })
            }
            thread.name = "fetchly.ftp"
            thread.start()
        }
    }

    /// What Home shows for an FTP link: its name, and its size when the
    /// server tells it without a password beyond the link's own.
    static func linkInfo(_ link: String, timeout: Int) async -> FileLinkInfo {
        let parsed = URL(string: link).map(HTTPAuthentication.split)
        let name = FilenameResolver.sanitize(parsed?.url.lastPathComponent ?? "")
        var info: Info?
        if let parsed {
            info = try? await onOwnThread {
                try FTPClient.info(parsed.url, signIn: parsed.signIn, on: Connection(), timeout: timeout)
            }
        }
        return FileLinkInfo(
            url: link, fileName: name.isEmpty ? "download" : name, size: info?.size, contentType: nil,
            canResume: info?.size != nil
        )
    }

    static func handles(_ url: String) -> Bool {
        guard let scheme = URL(string: url)?.scheme?.lowercased() else { return false }
        return scheme == "ftp" || scheme == "ftps"
    }

    /// The file's size and date, without downloading it.
    static func info(_ url: URL, signIn: SignIn?, on connection: Connection, timeout: Int = 20) throws -> Info {
        let result = try run(url, signIn: signIn, on: connection, offset: 0, infoOnly: true, timeout: timeout, stall: timeout)
        return Info(
            size: result.size >= 0 ? result.size : nil,
            modified: result.modified > 0 ? Date(timeIntervalSince1970: TimeInterval(result.modified)) : nil
        )
    }

    /// Downloads from `offset`, handing each piece to `write`; `write` or
    /// `shouldStop` returning false or true ends it early, which throws.
    static func fetch(
        _ url: URL, signIn: SignIn?, on connection: Connection, offset: Int64, stall: Int,
        write: @escaping (UnsafeRawBufferPointer) -> Bool, shouldStop: @escaping () -> Bool
    ) throws {
        _ = try run(
            url, signIn: signIn, on: connection, offset: offset, infoOnly: false, timeout: 30, stall: stall,
            write: write, shouldStop: shouldStop
        )
    }

    private final class Calls {
        let write: ((UnsafeRawBufferPointer) -> Bool)?
        let shouldStop: (() -> Bool)?

        init(write: ((UnsafeRawBufferPointer) -> Bool)?, shouldStop: (() -> Bool)?) {
            self.write = write
            self.shouldStop = shouldStop
        }
    }

    private static func run(
        _ url: URL, signIn: SignIn?, on connection: Connection, offset: Int64, infoOnly: Bool, timeout: Int, stall: Int,
        write: ((UnsafeRawBufferPointer) -> Bool)? = nil, shouldStop: (() -> Bool)? = nil
    ) throws -> fc_result {
        let calls = Calls(write: write, shouldStop: shouldStop)
        let context = Unmanaged.passRetained(calls)
        defer { context.release() }
        var result = fc_result()
        var error = [CChar](repeating: 0, count: 512)
        let code: Int32 = url.absoluteString.withCString { link in
            withOptionalCString(signIn?.user) { user in
                withOptionalCString(signIn?.password) { password in
                    var request = fc_request(
                        url: link, user: user, password: password, offset: offset, connect_timeout: timeout,
                        stall_seconds: stall, info_only: infoOnly ? 1 : 0
                    )
                    return fc_transfer(
                        connection.handle, &request, context.toOpaque(),
                        { context, data, length in
                            let calls = Unmanaged<Calls>.fromOpaque(context!).takeUnretainedValue()
                            guard let write = calls.write else { return 0 }
                            return write(UnsafeRawBufferPointer(start: data, count: length)) ? 0 : 1
                        },
                        { context in
                            let calls = Unmanaged<Calls>.fromOpaque(context!).takeUnretainedValue()
                            return calls.shouldStop?() == true ? 1 : 0
                        },
                        &result, &error, error.count
                    )
                }
            }
        }
        guard code != 0 else { return result }
        // 78 is a missing file; 19 (couldn't RETR) is one too when the
        // server answered 550.
        if code == 67 { throw FTPError.needsSignIn }
        if code == 78 || (code == 19 && result.reply == 550) { throw FTPError.notFound }
        let message = String(decoding: error.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        throw FTPError.failed(code: code, message: message)
    }

    private static func withOptionalCString<T>(_ text: String?, _ body: (UnsafePointer<CChar>?) -> T) -> T {
        guard let text else { return body(nil) }
        return text.withCString(body)
    }
}
