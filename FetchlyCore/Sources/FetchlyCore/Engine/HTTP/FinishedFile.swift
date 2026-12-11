import CoreServices
import Foundation

/// Marks a file as downloaded from the internet, as Safari does: the
/// quarantine flag makes Gatekeeper check an app, disk image or installer
/// before it first opens, and "Where from" in Finder's Get Info shows the
/// link it came from.
enum FinishedFile {
    static func markDownloaded(_ file: URL, from source: URL, referrer: URL?) {
        var values = URLResourceValues()
        var properties: [String: Any] = [
            kLSQuarantineAgentNameKey as String: "Fetchly",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineDataURLKey as String: source,
        ]
        if let referrer { properties[kLSQuarantineOriginURLKey as String] = referrer }
        values.quarantineProperties = properties
        var target = file
        try? target.setResourceValues(values)

        let origins = [source.absoluteString] + (referrer.map { [$0.absoluteString] } ?? [])
        if let plist = try? PropertyListSerialization.data(fromPropertyList: origins, format: .binary, options: 0) {
            _ = plist.withUnsafeBytes { buffer in
                setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", buffer.baseAddress, buffer.count, 0, 0)
            }
        }
    }
}
