import Foundation

/// Waits until `condition` holds, for `timeout` at most. A fixed sleep before
/// a check is too short on a busy machine; the check itself comes after this.
func eventually(timeout: Duration = .seconds(5), _ condition: () async -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while await !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(20))
    }
}
