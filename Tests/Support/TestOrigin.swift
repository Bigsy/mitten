@testable import Mitten

extension FlowEvent.Origin {
    /// A verified origin in a capture of every app. Nothing exists at its path, so its rows take a
    /// `path:` identity labelled `name`.
    static func testApp(_ name: String, pid: Int32) -> Self {
        Self(pid: pid, path: "/opt/mitten-tests/" + name)
    }
}
