import Foundation

/// The actions after a download that run a program: extract with the
/// system's `bsdtar`, convert with ffmpeg, run a Shortcut. Opening the file
/// and showing it in Finder are the app's.
public enum PostProcessor {
    public enum Failure: Error, LocalizedError, Equatable {
        case failed(tool: String, message: String)

        public var errorDescription: String? {
            switch self {
            case .failed(let tool, let message): "\(tool): \(message)"
            }
        }
    }

    /// What `bsdtar` reads. Compressed single files (.gz alone) are left out:
    /// they hold one file, not a folder's worth.
    static let archiveSuffixes = [".zip", ".7z", ".rar", ".tar", ".tgz", ".tbz", ".txz", ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst"]

    public static func canExtract(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent.lowercased()
        return archiveSuffixes.contains { name.hasSuffix($0) }
    }

    /// Into a new folder beside the archive, named after it. `bsdtar` keeps
    /// every entry inside that folder: it drops a leading "/" and refuses
    /// "..". Returns the folder.
    public static func extract(_ path: String, bsdtar: URL = URL(fileURLWithPath: "/usr/bin/bsdtar")) async throws -> URL {
        let archive = URL(fileURLWithPath: path)
        let name = archive.lastPathComponent
        let suffix = archiveSuffixes.filter { name.lowercased().hasSuffix($0) }.max { $0.count < $1.count } ?? ""
        let base = String(name.dropLast(suffix.count))
        let folder = uniqueURL(in: archive.deletingLastPathComponent(), base: base.isEmpty ? name : base, ext: nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            try await run(bsdtar, ["-xf", archive.path, "-C", folder.path], tool: "bsdtar")
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return folder
    }

    /// Writes a new file beside the original, which stays. Returns it.
    public static func convert(_ path: String, to preset: ConvertPreset, ffmpeg: URL) async throws -> URL {
        let input = URL(fileURLWithPath: path)
        let output = uniqueURL(
            in: input.deletingLastPathComponent(), base: input.deletingPathExtension().lastPathComponent, ext: preset.rawValue
        )
        let codec: [String]
        switch preset {
        case .mp4: codec = ["-c:v", "h264_videotoolbox"] + videoQuality + ["-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart"]
        case .mp3: codec = ["-vn", "-c:a", "libmp3lame", "-q:a", "2"]
        case .m4a: codec = ["-vn", "-c:a", "aac", "-b:a", "192k"]
        }
        do {
            try await run(ffmpeg, ["-hide_banner", "-nostdin", "-i", input.path] + codec + [output.path], tool: "ffmpeg")
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        return output
    }

    /// H.264 is encoded by the Mac's own VideoToolbox, as the bundled ffmpeg
    /// has no GPL encoder. Apple silicon's encoder takes a quality; Intel's
    /// only a bit rate. The app and its ffmpeg are always the same chip.
    private static var videoQuality: [String] {
        #if arch(arm64)
        ["-q:v", "65"]
        #else
        ["-b:v", "8M"]
        #endif
    }

    public static func runShortcut(
        _ name: String, input path: String, shortcuts: URL = URL(fileURLWithPath: "/usr/bin/shortcuts")
    ) async throws {
        try await run(shortcuts, ["run", name, "--input-path", path], tool: "Shortcuts")
    }

    /// `name.ext`, else `name (1).ext`, `name (2).ext`… as downloads are named.
    static func uniqueURL(in folder: URL, base: String, ext: String?) -> URL {
        func candidate(_ counter: Int) -> URL {
            let name = counter == 0 ? base : "\(base) (\(counter))"
            return folder.appendingPathComponent(ext.map { "\(name).\($0)" } ?? name)
        }
        var counter = 0
        while FileManager.default.fileExists(atPath: candidate(counter).path) { counter += 1 }
        return candidate(counter)
    }

    private static func run(_ executable: URL, _ arguments: [String], tool: String) async throws {
        let runner = try ProcessRunner(executableURL: executable, arguments: arguments)
        var lastError = ""
        var exitCode: Int32 = -1
        for await event in runner.events {
            switch event {
            case .stdoutLine: continue
            case .stderrLine(let line): if !line.trimmingCharacters(in: .whitespaces).isEmpty { lastError = line }
            case .terminated(let code): exitCode = code
            }
        }
        guard exitCode == 0 else {
            throw Failure.failed(tool: tool, message: lastError.isEmpty ? "exit code \(exitCode)" : lastError)
        }
    }
}
