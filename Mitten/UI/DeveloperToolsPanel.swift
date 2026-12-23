import AppKit
import SwiftUI

extension MittenLaunch {
    var canPresentDeveloperTools: Bool {
        !preview && !windowHasModal && !hasNativeModal && developerToolsPanel == nil &&
            document == nil && parcelSampleRequest == nil
    }

    func refreshDeveloperTools() {
        Task { [weak self] in
            let items = await Task.detached { DeveloperTools.current.inspect() }.value
            guard let self, developerToolsPanel == nil else { return }
            installedTools = Set(items.filter { $0.state == .installed }.flatMap(\.tools))
        }
    }

    func presentDeveloperTools(_ choice: DeveloperTools.Choice) {
        guard canPresentDeveloperTools else { return }
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .fullSizeContentView],
                            backing: .buffered, defer: false)
        panel.title = choice.title
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        let view = DeveloperToolsView(choice: choice, installer: .current) { [weak self, weak panel] in
            guard let self, let panel, developerToolsPanel === panel else { return }
            if let parent = panel.sheetParent { parent.endSheet(panel) }
            else { panel.close() }
            developerToolsPanel = nil
            refreshDeveloperTools()
        }
        let host = NSHostingView(rootView: view)
        host.safeAreaRegions = []
        panel.contentView = host
        panel.setContentSize(host.fittingSize)
        developerToolsPanel = panel
        if let window = inspectorWindow, window.isVisible, !window.isMiniaturized {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }
}

private extension DeveloperTools.Choice {
    var title: String {
        switch self {
        case .cli: "Command Line Tool"
        case .skill: "Agent Skill"
        case .both: "Developer Tools"
        }
    }

    var explanation: String {
        switch self {
        case .cli: "Run mitten from a terminal. The link follows updates to this copy of Mitten."
        case .skill: "Give your coding agent instructions for using Mitten. Choose where to link the bundled skill."
        case .both: "Use mitten in Terminal and teach a coding agent how to use it. You can also install these later from the Mitten menu."
        }
    }
}

struct DeveloperToolsView: View {
    let choice: DeveloperTools.Choice
    let installer: DeveloperTools
    let dismiss: () -> Void
    @State private var items: [DeveloperTools.Item] = []
    @State private var selected = Set<DeveloperTools.Tool>()
    @State private var removing: DeveloperTools.Item?
    @State private var message: String?
    @State private var busy = true
    @State private var binOnPath = false

    private var pending: [DeveloperTools.Item] {
        items.filter { $0.state == .available && selected.contains($0.id) }
    }

    private var action: String {
        if removing != nil { return "Uninstall" }
        if pending.count > 1 && pending.contains(where: { $0.id == .cli }) { return "Install Both" }
        return "Install"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: choice == .skill ? "book.closed" : "terminal")
                    .font(.system(size: 20, weight: .medium)).foregroundStyle(Theme.blue)
                    .frame(width: 40, height: 40)
                    .background(Theme.blue.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(choice.title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Text(choice.explanation).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(18)
            SheetRule()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if items.isEmpty { ProgressView().controlSize(.small) }
                    if items.contains(where: { $0.id != .cli && $0.state == .available }),
                       !items.contains(where: { $0.id != .cli && $0.suggested }) {
                        SheetNote("No agent configuration folders found. Select an agent to create its skills folder.")
                    }
                    ForEach(items) { item in row(item) }
                    if let removing {
                        SheetNote("Remove the \(removing.label) link? This leaves the bundled files in Mitten intact.",
                                  systemImage: "trash")
                    } else {
                        if items.contains(where: { $0.id == .cli && ($0.state == .available || $0.state == .installed) }) {
                            pathAdvice
                        }
                        if items.contains(where: { $0.id != .cli && $0.state == .installed }) {
                            SheetNote("Restart your agent if the Mitten skill hasn’t appeared.")
                        }
                        SheetNote("These links grant no access to traffic. Shell profiles stay unchanged.", systemImage: "lock")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18).padding(.vertical, 14)
                .disabled(busy)
            }
            .scrollBounceBehavior(.basedOnSize)
            SheetRule()
            HStack(spacing: 10) {
                if busy { ProgressView().controlSize(.small) }
                if let message, removing == nil {
                    Text(message).font(.callout).foregroundStyle(Theme.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(removing != nil || (message == nil && !pending.isEmpty) ? "Cancel" : "Done") {
                    if removing != nil { removing = nil }
                    else { dismiss() }
                }
                .buttonStyle(FlatButtonStyle(height: 28))
                .keyboardShortcut(.cancelAction)
                .disabled(busy && !items.isEmpty)
                if removing != nil || items.contains(where: { $0.state == .available }) {
                    Button(action) {
                        if let removing { apply([removing], install: false) }
                        else { apply(pending, install: true) }
                    }
                    .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
                    .disabled(busy || (removing == nil && pending.isEmpty))
                    .accessibilityIdentifier("tools-apply")
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        .font(Theme.control)
        .foregroundStyle(Theme.ink)
        .frame(width: 500, height: choice == .both ? 520 : (choice == .skill ? 460 : 320))
        .background(Theme.canvas)
        .task {
            let tools = installer
            let (snapshot, found) = await Task.detached { (tools.inspect(), tools.binOnPath) }.value
            guard !Task.isCancelled else { return }
            binOnPath = found
            update(snapshot)
            busy = false
        }
    }

    private var pathAdvice: some View {
        VStack(alignment: .leading, spacing: 5) {
            SheetNote(binOnPath ? "Check with command -v mitten in your terminal." :
                "Mitten’s PATH doesn’t include ~/.local/bin. If your shell can’t find mitten, run this in that shell.")
            if !binOnPath {
                Text(verbatim: #"export PATH="$HOME/.local/bin:$PATH""#)
                    .font(Theme.mono).textSelection(.enabled)
            }
        }
    }

    private func row(_ item: DeveloperTools.Item) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if item.state == .available && choice != .cli {
                    Toggle(item.label, isOn: Binding(
                        get: { selected.contains(item.id) },
                        set: { if $0 { selected.insert(item.id) } else { selected.remove(item.id) } }
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(removing != nil)
                } else {
                    Text(item.label).fontWeight(.semibold)
                }
                Spacer()
                if item.state == .installed {
                    Label("Installed", systemImage: "checkmark.circle").foregroundStyle(Theme.green)
                    Button("Uninstall…") { removing = item }
                        .buttonStyle(FlatButtonStyle(kind: .quiet, height: 22))
                        .disabled(removing != nil)
                        .accessibilityLabel("Uninstall \(item.label)")
                }
            }
            Text(verbatim: item.locations).font(Theme.mono).textSelection(.enabled)
            if item.shared { SheetNote("These agents share one skills folder and use the same link.") }
            switch item.state {
            case .conflict: SheetNote.problem("Another file or link is already here. Mitten will leave it alone.")
            case .inaccessible: SheetNote.problem("Check the folder’s permissions and reopen this panel.")
            case .missingResource: SheetNote.problem("This copy of Mitten is missing a required file. Reinstall the app.")
            case .translocated: SheetNote.problem("Move Mitten to Applications and reopen it before installing tools.")
            default: EmptyView()
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 8))
    }

    private func update(_ snapshot: [DeveloperTools.Item]) {
        items = snapshot.filter { choice == .both || (choice == .cli) == ($0.id == .cli) }
        selected = Set(items.filter(\.selectedByDefault).map(\.id))
    }

    private func apply(_ changes: [DeveloperTools.Item], install: Bool) {
        guard !busy, !changes.isEmpty else { return }
        busy = true
        let tools = installer
        Task {
            let report = await Task.detached { tools.apply(changes, install: install) }.value
            let previous = selected
            update(report.items)
            if choice != .cli {
                selected = previous.intersection(items.filter { $0.state == .available }.map(\.id))
            }
            message = report.message
            removing = nil
            busy = false
        }
    }
}
