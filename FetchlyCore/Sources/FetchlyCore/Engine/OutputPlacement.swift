import Foundation

/// Moves finished files from a download's work folder to the folder the
/// user chose. Shared by every engine.
enum OutputPlacement {
    /// Appends " (1)", " (2)", … before the extension until the name is free.
    /// `moveItem`/`copyItem` both fail outright against an existing
    /// destination, so without this, re-downloading a video whose file is
    /// already in the output folder reported an error and deleted the
    /// finished file along with its temp dir.
    static func uniqueDestination(filename: String, outputDir: String) -> URL {
        let directory = URL(fileURLWithPath: outputDir)
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = directory.appendingPathComponent(filename)
        var counter = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let numbered = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = directory.appendingPathComponent(numbered)
            counter += 1
        }
        return candidate
    }

    /// Moves the finished file out of its work folder into the user's
    /// chosen output folder. Falls back to copy+delete when the rename fails
    /// across filesystem boundaries. Throws the copy's error (the more
    /// informative of the two) so the caller can show why.
    static func moveToOutputDir(tempPath: String, outputDir: String) throws -> String {
        let tempURL = URL(fileURLWithPath: tempPath)
        // The folder is only ever checked when the user picks it; by the time
        // a download finishes it may have been renamed or deleted, and a
        // missing folder is not a reason to lose the file. A folder on an
        // unplugged volume can't be created either, and then the move below
        // reports that properly.
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: outputDir), withIntermediateDirectories: true
        )
        let destURL = uniqueDestination(filename: tempURL.lastPathComponent, outputDir: outputDir)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destURL)
        } catch {
            try FileManager.default.copyItem(at: tempURL, to: destURL)
            try? FileManager.default.removeItem(at: tempURL)
        }
        return destURL.path
    }

    /// Moves whatever is still sitting in the work folder after the main
    /// file has been taken out — the per-chapter files `--split-chapters`
    /// writes. Best-effort on purpose: the download itself has already
    /// succeeded, so a chapter file that can't be moved is worth skipping,
    /// not worth failing the whole download over.
    @discardableResult
    static func moveLeftoverFiles(tempDir: URL, outputDir: String) -> [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: tempDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        )) ?? []
        return contents
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? moveToOutputDir(tempPath: $0.path, outputDir: outputDir) }
    }
}
