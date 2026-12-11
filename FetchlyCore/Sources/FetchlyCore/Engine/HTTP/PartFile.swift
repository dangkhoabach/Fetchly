import Foundation

enum PartFileError: Error, LocalizedError, Equatable {
    case notEnoughSpace(needed: Int64, available: Int64)
    case cannotOpen(path: String, errno: Int32)
    case writeFailed(errno: Int32)

    var errorDescription: String? {
        switch self {
        case .notEnoughSpace(let needed, let available):
            let formatter = ByteCountFormatter()
            return "Not enough free space: the file needs \(formatter.string(fromByteCount: needed)), "
                + "the disk has \(formatter.string(fromByteCount: available))."
        case .cannotOpen(let path, let code):
            return "Couldn't create \(path): \(String(cString: strerror(code)))"
        case .writeFailed(let code):
            return "Couldn't write the file: \(String(cString: strerror(code)))"
        }
    }
}

/// The file a transfer writes into, next to where the finished file will be
/// (`<name>.fetchlydownload`), so finishing is a rename on the same disk.
/// Writes go to absolute offsets, so connections never wait on each other's
/// position, and the file is sized up front: on APFS that costs nothing
/// (sparse), and a full disk shows up before the first byte, not at 97%.
final class PartFile: @unchecked Sendable {
    static let fileExtension = "fetchlydownload"

    let url: URL
    private let descriptor: Int32
    private let lock = NSLock()
    private var isClosed = false

    private init(url: URL, descriptor: Int32) {
        self.url = url
        self.descriptor = descriptor
    }

    /// Opens the file, creating it if needed. With a known size, checks the
    /// free space for what is still missing and extends the file to its size.
    static func open(at url: URL, size: Int64?, alreadyWritten: Int64 = 0) throws -> PartFile {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size, size > alreadyWritten {
            let missing = size - alreadyWritten
            let values = try? url.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            if let available = values?.volumeAvailableCapacityForImportantUsage, available < missing {
                throw PartFileError.notEnoughSpace(needed: missing, available: available)
            }
        }
        let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else { throw PartFileError.cannotOpen(path: url.path, errno: errno) }
        if let size, size > 0, ftruncate(descriptor, off_t(size)) != 0 {
            let code = errno
            Darwin.close(descriptor)
            throw PartFileError.writeFailed(errno: code)
        }
        return PartFile(url: url, descriptor: descriptor)
    }

    func write(_ data: Data, at offset: Int64) throws {
        try data.withUnsafeBytes { buffer in
            guard var pointer = buffer.baseAddress else { return }
            var left = buffer.count
            var position = off_t(offset)
            while left > 0 {
                let written = pwrite(descriptor, pointer, left, position)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw PartFileError.writeFailed(errno: errno)
                }
                left -= written
                position += off_t(written)
                pointer += written
            }
        }
    }

    /// Everything written so far is on disk once this returns, which is
    /// what makes a checkpoint taken just before it safe to store.
    func sync() {
        lock.withLock {
            guard !isClosed else { return }
            _ = fsync(descriptor)
        }
    }

    func close() {
        lock.withLock {
            guard !isClosed else { return }
            isClosed = true
            _ = fsync(descriptor)
            _ = Darwin.close(descriptor)
        }
    }

    deinit {
        close()
    }

    /// `<name>.fetchlydownload` for a finished name.
    static func url(forFinalName name: String, in directory: String) -> URL {
        URL(fileURLWithPath: directory).appendingPathComponent("\(name).\(fileExtension)")
    }

    /// The finished name a part file stands for.
    static func finalName(of partURL: URL) -> String {
        partURL.deletingPathExtension().lastPathComponent
    }
}
