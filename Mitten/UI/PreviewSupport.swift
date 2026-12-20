#if DEBUG
import AppKit
import SwiftUI

struct PreviewWindowSize: NSViewRepresentable {
    let size: CGSize

    func makeNSView(context: Context) -> Sizer { Sizer(size: size) }
    func updateNSView(_ view: Sizer, context: Context) {}

    final class Sizer: NSView {
        let size: CGSize
        init(size: CGSize) {
            self.size = size
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak window] in
                guard let window else { return }
                let origin = CGPoint(x: window.frame.minX, y: window.frame.maxY - self.size.height)
                window.setFrame(CGRect(origin: origin, size: self.size), display: true)
            }
        }
    }
}

extension PreviewFixture {
    /// `--scope-cycle`: hides and restores the selected row through scope and filter changes, logging each step to
    /// stderr. Clearing a filter that hid the selection is where AppKit's reentrant NSTableView delegate warning
    /// shows up, so count it with `open -g -n --stderr <file> Mitten.app --args --preview --scope-cycle`.
    @MainActor
    static func cycleScopes(in store: FlowStore, rounds: Int = 3) async {
        func step(_ label: String, _ change: () -> Void) async {
            try? await Task.sleep(for: .milliseconds(500))
            FileHandle.standardError.write(Data("scope-cycle \(label)\n".utf8))
            change()
        }
        for round in 1...rounds {
            if let domain = TrafficScope.domain("https://api.parcel.test") {
                await step("\(round) domain hides selection") { store.setScope(domain) }
                await step("\(round) all traffic restores it") { store.setScope(.all) }
            }
            await step("\(round) app keeps it") { store.setScope(.app(target)) }
            await step("\(round) filter hides it") {
                store.setScope(.all)
                store.setFilter("status:5xx")
            }
            await step("\(round) clearing the filter restores it") { store.setFilter("") }
        }
        await step("finished") {}
    }

    @MainActor
    static func playHeaderFixture(into store: FlowStore) async {
        guard let session = store.sessionID else { return }
        for (delay, frame) in [(4, headerFixtureCompletion(in: session)), (5, headerFixtureReplacement(in: session))] {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard store.sessionID == session else { return }
            store.apply([frame], from: session)
        }
    }
}
#endif
