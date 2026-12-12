import Foundation

/// What a site's robots.txt asks crawlers to leave alone: the Disallow
/// lines of the group for Fetchly, else of the group for every crawler.
/// Allow lines win over a shorter Disallow, as the standard (RFC 9309) says.
struct RobotsRules: Equatable {
    var allow: [String] = []
    var disallow: [String] = []

    static let everything = RobotsRules()

    static func parse(_ text: String, agent: String = "fetchly") -> RobotsRules {
        var groups: [(agents: [String], rules: RobotsRules)] = []
        var agents: [String] = []
        var rules = RobotsRules()
        var lastWasAgent = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            guard let colon = line.firstIndex(of: ":") else { continue }
            let field = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch field {
            case "user-agent":
                if !lastWasAgent, !agents.isEmpty {
                    groups.append((agents, rules))
                    agents = []
                    rules = RobotsRules()
                }
                agents.append(value.lowercased())
                lastWasAgent = true
            case "disallow":
                if !value.isEmpty { rules.disallow.append(value) }
                lastWasAgent = false
            case "allow":
                if !value.isEmpty { rules.allow.append(value) }
                lastWasAgent = false
            default:
                lastWasAgent = false
            }
        }
        if !agents.isEmpty { groups.append((agents, rules)) }
        let own = groups.first { $0.agents.contains { agent.lowercased().hasPrefix($0) && $0 != "*" } }
        return (own ?? groups.first { $0.agents.contains("*") })?.rules ?? .everything
    }

    /// `path` with its query, as the request would send it.
    func allows(_ path: String) -> Bool {
        let longestDisallow = disallow.filter { matches($0, path) }.map(\.count).max() ?? -1
        let longestAllow = allow.filter { matches($0, path) }.map(\.count).max() ?? -1
        return longestDisallow < 0 || longestAllow >= longestDisallow
    }

    /// Prefix matching with "*" for any run of characters and "$" for the end.
    private func matches(_ pattern: String, _ path: String) -> Bool {
        var pattern = Substring(pattern)
        let anchored = pattern.hasSuffix("$")
        if anchored { pattern = pattern.dropLast() }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false)
        var rest = Substring(path)
        for (index, part) in parts.enumerated() {
            if index == 0 {
                guard rest.hasPrefix(part) else { return false }
                rest = rest.dropFirst(part.count)
            } else if let range = rest.range(of: part) {
                rest = rest[range.upperBound...]
            } else {
                return false
            }
        }
        return !anchored || rest.isEmpty || parts.last?.isEmpty == true
    }
}
