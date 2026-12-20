import Foundation

/// Stops a capture engine after its event socket has closed: wait for the engine to stop by itself, then SIGTERM, then SIGKILL.
enum EngineShutdown {
    /// On end of file the engine first waits up to 2 s (PROVIDER_LIMIT, Engine/mitten_events.py) for the
    /// extension to acknowledge its quiesce, then resumes every paused flow and keeps serving those clients
    /// for up to CLOSE_GRACE (1.5 s). Allow both and a margin, measured from closure.
    static let liveGrace: Duration = .milliseconds(4500)
    /// Before capture is live nothing can be paused.
    static let startupGrace: Duration = .milliseconds(400)
    static let killGrace: Duration = .seconds(2)

    static func grace(live: Bool) -> Duration { live ? liveGrace : startupGrace }

    @MainActor
    static func run(after socket: EventSocket?, grace: Duration, killGrace: Duration = killGrace,
                    isRunning: @MainActor () -> Bool, signal: @MainActor (Int32) -> Void) async {
        await socket?.waitUntilClosed()
        try? await Task.sleep(for: grace)
        guard isRunning() else { return }
        signal(SIGTERM)
        try? await Task.sleep(for: killGrace)
        guard isRunning() else { return }
        signal(SIGKILL)
    }
}
