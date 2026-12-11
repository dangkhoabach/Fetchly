import Foundation
import Network

/// Calls back when the Mac starts using another network, not on every
/// update: only when, once connected, the set of interfaces in use differs
/// from the last one seen connected.
final class NetworkPathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "fetchly.network-path")
    private var last: [String]?

    init(onChange: @escaping @Sendable () -> Void) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            let interfaces = path.availableInterfaces.map(\.name)
            defer { self.last = interfaces }
            if let last = self.last, last != interfaces { onChange() }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }
}
