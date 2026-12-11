import Foundation

/// When a failed request is tried again. Exponential with full jitter, so
/// connections that failed together don't come back together; a server's
/// `Retry-After` is honoured when it asks for longer.
struct RetryPolicy: Sendable {
    var maxAttempts = 8
    var base: TimeInterval = 1
    var cap: TimeInterval = 60

    /// Nil once the attempts are used up. `attempt` counts from 1.
    func delay(attempt: Int, retryAfter: TimeInterval?, random: Double = Double.random(in: 0...1)) -> TimeInterval? {
        guard attempt <= maxAttempts else { return nil }
        let exponential = min(cap, base * pow(2, Double(attempt - 1)))
        let jittered = exponential / 2 + exponential / 2 * random
        return max(jittered, min(retryAfter ?? 0, 10 * cap))
    }

    /// Statuses that mean "too many requests from you" rather than "this
    /// file is gone": the host gets fewer connections, not an error.
    static func isThrottling(_ status: Int) -> Bool {
        status == 429 || status == 503 || status == 403
    }

    static func isRetryable(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed, .resourceUnavailable,
             .internationalRoamingOff, .dataNotAllowed, .callIsActive, .badServerResponse:
            return true
        default:
            return false
        }
    }
}

/// A token bucket in bytes. `consume` says how long the caller must wait
/// before reading more, which is how a connection is slowed: its task is
/// suspended for that long. Not thread-safe; `RateLimiter` wraps it.
struct TokenBucket: Sendable {
    /// Bytes per second; nil or 0 is unlimited.
    var rate: Int64?
    private var tokens: Double = 0
    private var last: TimeInterval?

    init(rate: Int64?) {
        self.rate = rate
    }

    mutating func consume(_ bytes: Int, now: TimeInterval) -> TimeInterval {
        guard let rate, rate > 0 else { return 0 }
        let perSecond = Double(rate)
        if let last {
            // At most a quarter second of burst, so a long idle stretch
            // doesn't turn into a spike above the limit.
            tokens = min(perSecond / 4, tokens + (now - last) * perSecond)
        }
        last = now
        tokens -= Double(bytes)
        return tokens >= 0 ? 0 : -tokens / perSecond
    }

    /// How long until what was taken is paid back, taking nothing more.
    func owed(now: TimeInterval) -> TimeInterval {
        guard let rate, rate > 0, let last else { return 0 }
        let perSecond = Double(rate)
        let available = tokens + (now - last) * perSecond
        return available >= 0 ? 0 : -available / perSecond
    }
}

/// Speed limits shared between threads: one bucket for everything, one per
/// download and one per server rule. A connection waits for whichever is the
/// slowest.
final class RateLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var global = TokenBucket(rate: nil)
    private var perDownload: [Int64: TokenBucket] = [:]
    /// By the host a rule names; it covers that host's subdomains too.
    private var perRule: [String: TokenBucket] = [:]
    /// Which rule each host seen so far falls under, nil for none.
    private var ruleOf: [String: String?] = [:]

    func setGlobalRate(_ rate: Int64?) {
        lock.withLock { global.rate = rate }
    }

    func setHostRates(_ rules: [HostRule]) {
        lock.withLock {
            var buckets: [String: TokenBucket] = [:]
            for rule in rules {
                guard let rate = rule.rateLimit, rate > 0 else { continue }
                var bucket = perRule[rule.host] ?? TokenBucket(rate: nil)
                bucket.rate = rate
                buckets[rule.host] = bucket
            }
            perRule = buckets
            ruleOf = [:]
        }
    }

    /// Call with `lock` held.
    private func ruleBucketKey(_ host: String?) -> String? {
        guard let host, !perRule.isEmpty else { return nil }
        if let known = ruleOf[host] { return known }
        let key = HostRule.matching(host, in: perRule.keys.map { HostRule(host: $0) })?.host
        ruleOf[host] = key
        return key
    }

    func setRate(_ rate: Int64?, for id: Int64) {
        lock.withLock {
            if rate == nil { perDownload[id] = nil } else { perDownload[id, default: TokenBucket(rate: nil)].rate = rate }
        }
    }

    func forget(_ id: Int64) {
        _ = lock.withLock { perDownload.removeValue(forKey: id) }
    }

    func consume(
        _ bytes: Int, for id: Int64, host: String? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> TimeInterval {
        lock.withLock {
            let shared = global.consume(bytes, now: now)
            let own = perDownload[id]?.consume(bytes, now: now) ?? 0
            let server = ruleBucketKey(host).map { perRule[$0]?.consume(bytes, now: now) ?? 0 } ?? 0
            return max(shared, own, server)
        }
    }

    /// The tightest of the speed limits that apply to `id`, if any.
    func rate(for id: Int64, host: String? = nil) -> Int64? {
        lock.withLock {
            [global.rate, perDownload[id]?.rate, ruleBucketKey(host).flatMap { perRule[$0]?.rate }]
                .compactMap { $0 }.filter { $0 > 0 }.min()
        }
    }

    /// How long a connection of `id` should still wait before it reads more.
    func owed(for id: Int64, host: String? = nil, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
        lock.withLock {
            max(
                global.owed(now: now), perDownload[id]?.owed(now: now) ?? 0,
                ruleBucketKey(host).map { perRule[$0]?.owed(now: now) ?? 0 } ?? 0
            )
        }
    }
}

/// How many connections a host gets, counted over every download to that
/// host. A host that answers with 429, 503 or 403 is given one fewer, and
/// the lower number is remembered.
final class HostPolicy: @unchecked Sendable {
    static let defaultCap = 8

    private let lock = NSLock()
    /// What each host allowed before it answered 429 or 503.
    private var caps: [String: Int] = [:]
    private var rules: [HostRule] = []
    private var inUse: [String: Int] = [:]
    private var defaultCap: Int
    /// Transfers with no connection that wait for a slot of the host. While
    /// one waits, the others take no more slots, so a download that starts
    /// while the host is busy isn't left without any.
    private var waiting: [String: Set<ObjectIdentifier>] = [:]

    init(defaultCap: Int = HostPolicy.defaultCap, knownCaps: [String: Int] = [:]) {
        self.defaultCap = defaultCap
        self.caps = knownCaps
    }

    /// The user's ceiling; a lower cap learned from a host still holds.
    func setDefaultCap(_ cap: Int) {
        lock.withLock { defaultCap = max(1, cap) }
    }

    /// A server rule's number of connections replaces the default ceiling
    /// for its host, above or below it.
    func setRules(_ rules: [HostRule]) {
        lock.withLock { self.rules = rules.filter { $0.maxConnections != nil } }
    }

    /// What the hosts allowed so far, as stored; replaces what is known.
    func setLearnedCaps(_ caps: [String: Int]) {
        lock.withLock { self.caps = caps }
    }

    func cap(for host: String) -> Int {
        lock.withLock { currentCap(host) }
    }

    /// Call with `lock` held.
    private func currentCap(_ host: String) -> Int {
        let ceiling = HostRule.matching(host, in: rules)?.maxConnections.map { max(1, $0) } ?? defaultCap
        return min(caps[host] ?? ceiling, ceiling)
    }

    /// Takes a connection slot for the host, or says there is none. A
    /// transfer asking for its first connection (`alone`) waits in line
    /// when there is none; the others' requests give way to that line.
    func acquire(_ host: String, for transfer: ObjectIdentifier? = nil, alone: Bool = false) -> Bool {
        lock.withLock {
            let cap = currentCap(host)
            var others = waiting[host, default: []]
            if let transfer { others.remove(transfer) }
            guard inUse[host, default: 0] < cap, alone || others.isEmpty else {
                if alone, let transfer { waiting[host, default: []].insert(transfer) }
                return false
            }
            if let transfer { removeWaiter(transfer, of: host) }
            inUse[host, default: 0] += 1
            return true
        }
    }

    /// Whether another transfer waits in line for this host.
    func othersWait(_ host: String, besides transfer: ObjectIdentifier) -> Bool {
        lock.withLock { !(waiting[host, default: []].subtracting([transfer]).isEmpty) }
    }

    /// For a transfer that ends while it waits in line.
    func stopWaiting(_ host: String, for transfer: ObjectIdentifier) {
        lock.withLock { removeWaiter(transfer, of: host) }
    }

    /// Call with `lock` held.
    private func removeWaiter(_ transfer: ObjectIdentifier, of host: String) {
        waiting[host]?.remove(transfer)
        if waiting[host]?.isEmpty == true { waiting[host] = nil }
    }

    func release(_ host: String) {
        lock.withLock {
            let left = inUse[host, default: 0] - 1
            inUse[host] = left > 0 ? left : nil
        }
    }

    /// Lowers the host's cap to one below what it was refusing, never below
    /// one. Returns the new cap when it changed, for the caller to store.
    func throttled(_ host: String) -> Int? {
        lock.withLock {
            let current = min(currentCap(host), max(1, inUse[host, default: 1]))
            let lowered = max(1, current - 1)
            guard lowered < currentCap(host) else { return nil }
            caps[host] = lowered
            return lowered
        }
    }
}

extension DownloadProgress {
    /// The same shape yt-dlp prints (" 42.3%", "5.20MiB/s", "01:05"), so
    /// both engines look alike in the queue.
    static func transfer(written: Int64, total: Int64?, bytesPerSecond: Double) -> DownloadProgress {
        let percent: String
        if let total, total > 0 {
            percent = String(format: "%.1f%%", min(100, Double(written) / Double(total) * 100))
        } else {
            percent = ""
        }
        let speed = bytesPerSecond > 0 ? formatBytes(bytesPerSecond) + "/s" : ""
        var eta = ""
        if let total, bytesPerSecond > 0, total > written {
            let seconds = Int((Double(total - written) / bytesPerSecond).rounded(.up))
            eta = seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                : String(format: "%02d:%02d", seconds / 60, seconds % 60)
        }
        return DownloadProgress(percent: percent, speed: speed, eta: eta)
    }

    public static func formatBytes(_ bytes: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = bytes
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(Int(value))B" : String(format: "%.2f%@", value, units[unit])
    }
}
