import Foundation

/// Trackers as text to edit: one address per line, a blank line between
/// tiers, as other torrent apps write them.
public enum TrackerList {
    public static func text(_ trackers: [TorrentTracker]) -> String {
        let tiers = Dictionary(grouping: trackers, by: \.tier).sorted { $0.key < $1.key }
        return tiers.map { $0.value.map(\.url).joined(separator: "\n") }.joined(separator: "\n\n")
    }

    /// The trackers in `text`, each with its tier; throws on a line that
    /// isn't a tracker address, naming it.
    public static func parse(_ text: String) throws -> [(url: String, tier: Int)] {
        var trackers: [(url: String, tier: Int)] = []
        var tier = 0
        var tierHasTrackers = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let address = line.trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty else {
                if tierHasTrackers { tier += 1 }
                tierHasTrackers = false
                continue
            }
            guard let scheme = URL(string: address)?.scheme?.lowercased(), ["http", "https", "udp"].contains(scheme),
                  URL(string: address)?.host?.isEmpty == false
            else { throw TorrentError.rejected("Not a tracker address: \(address)") }
            if !trackers.contains(where: { $0.url == address }) { trackers.append((address, tier)) }
            tierHasTrackers = true
        }
        return trackers
    }
}
