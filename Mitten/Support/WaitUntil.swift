import Foundation

/// Blocks the calling thread, checking `done` every `interval` until it returns true or `deadline` passes.
/// For work already off the main actor that waits on something outside Swift concurrency, such as a child
/// process or a file lock. `done` always runs at least once. Returns whether it returned true.
@discardableResult
func waitUntil(_ deadline: ContinuousClock.Instant, interval: Duration, _ done: () throws -> Bool) rethrows -> Bool {
    while true {
        if try done() { return true }
        guard ContinuousClock.now < deadline else { return false }
        let (seconds, attoseconds) = interval.components
        Thread.sleep(forTimeInterval: Double(seconds) + Double(attoseconds) / 1e18)
    }
}
