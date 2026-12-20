import AppKit
import SwiftUI

struct TrafficScopeBar<Paused: View>: View {
    let store: FlowStore
    let savedRuleCount: Int
    let canEditRequests: Bool
    /// The sidebar's footer carries the count; without the sidebar the scope bar does.
    var showsCount = false
    let showRules: (() -> Void)?
    let newRequest: () -> Void
    @ViewBuilder let paused: () -> Paused

    var body: some View {
        HStack(spacing: 8) {
            Text(store.scope.displayTitle).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            if store.hasScope {
                Text(store.scope.kind == .domain ? "All ports" : store.scope == .mitten ? "Sent from Mitten" : "Captured app")
                    .foregroundStyle(Theme.tertiary).lineLimit(1)
                Button { store.setScope(.all) } label: { Label("Apps", systemImage: "xmark") }
                    .buttonStyle(FlatButtonStyle(kind: .quiet))
            }
            if showsCount && store.hasRows {
                // The count keeps its width; a long scope title truncates instead.
                Text(store.totals.summary)
                    .font(Theme.meta)
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
            }
            Spacer(minLength: 4)
            paused()
            if let showRules {
                Button(action: showRules) {
                    Label("Rules · \(savedRuleCount)", systemImage: "list.bullet.rectangle")
                }
                // A tint reports state: purple while saved rules exist, as on the Paused button beside it.
                .buttonStyle(FlatButtonStyle(kind: savedRuleCount == 0 ? .neutral : .tinted(Theme.purple)))
                .help("Manage saved development rules")
            }
            Button(action: newRequest) {
                Label("New Request", systemImage: "plus")
            }
            .buttonStyle(FlatButtonStyle())
            .help("New Request · ⌘N")
            .accessibilityIdentifier("new-request")
            .disabled(!canEditRequests)
        }
        .font(Theme.control)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .hairline()
    }
}
