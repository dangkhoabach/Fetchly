import Foundation

/// One connection of a transfer: its own ephemeral `URLSession`, so its own
/// TCP connection, fetching one segment's bytes request by request. Every
/// decision is the transfer's; this only forwards what the session reports.
/// Mutable fields are only touched while holding the transfer's lock.
final class SegmentConnection: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Failure: Equatable {
        /// The server says the file is no longer the one being continued.
        case changed
        /// 429, 503 or 403: too many requests from here.
        case throttled(status: Int, retryAfter: TimeInterval?)
        case retryable(retryAfter: TimeInterval?, message: String, status: Int?)
        case stalled
        /// Asked to open again, after a network change or a wake.
        case reconnect
        case fatal(String, status: Int?)
    }

    private weak var transfer: HTTPTransfer?
    var segmentIndex: Int
    var attempts = 0
    var failure: Failure?
    /// The byte the current request starts at, and its last byte.
    var requestStart: Int64 = 0
    var requestEnd: Int64 = 0
    var lastActivity = ProcessInfo.processInfo.systemUptime
    var isRateSuspended = false
    var hasTask: Bool { task != nil }

    private var session: URLSession!
    private var task: URLSessionDataTask?

    init(transfer: HTTPTransfer, segmentIndex: Int) {
        self.transfer = transfer
        self.segmentIndex = segmentIndex
        super.init()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: HTTPRequestHeaders.sessionConfiguration(), delegate: self, delegateQueue: queue)
    }

    func begin(_ request: URLRequest) {
        failure = nil
        isRateSuspended = false
        lastActivity = ProcessInfo.processInfo.systemUptime
        let task = session.dataTask(with: request)
        self.task = task
        task.resume()
    }

    func cancelRequest() {
        task?.cancel()
    }

    /// Ends the session for good; the connection is not used again.
    func close() {
        task = nil
        session.invalidateAndCancel()
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        let accepted = transfer?.accept(response, on: self) ?? false
        completionHandler(accepted ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer else {
            dataTask.cancel()
            return
        }
        let (result, wait) = transfer.receive(data, on: self)
        if wait > 0 { holdForSpeedLimit(transfer, wait) }
        if result == .enough { dataTask.cancel() }
    }

    /// Holds this connection's own delegate queue until the speed limit is
    /// paid back. URLSession stops reading the socket once its small buffer
    /// is full, so the server slows down too; suspending the task doesn't do
    /// that reliably, it goes on reading ahead. Checks every quarter second,
    /// so a pause or a lifted limit is seen soon.
    private func holdForSpeedLimit(_ transfer: HTTPTransfer, _ wait: TimeInterval) {
        var owed = wait
        while owed > 0.001 {
            Thread.sleep(forTimeInterval: min(owed, 0.25))
            owed = transfer.rateOwed()
        }
        transfer.rateWaitEnded(on: self)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard let transfer else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        Task {
            let (disposition, credential) = await transfer.answer(challenge)
            completionHandler(disposition, credential)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard task === self.task else { return }
        self.task = nil
        transfer?.ended(self, error: error)
    }
}
