import AppKit
import SwiftUI

struct SavedFiltersPopover: View {
    let library: SavedFilters
    let store: FlowStore
    let canUse: () -> Bool
    let apply: (String) -> Void
    let transferAvailable: Bool
    let transfer: (SavedFilterTransfer.Action) -> Void
    let dismiss: () -> Void
    @State private var draftQuery: String?
    @State private var name = ""
    @State private var error: String?
    @FocusState private var focus: Focus?

    private enum Focus { case saveCurrent, name }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopoverHeader(draftQuery == nil ? "Saved Filters" : "Save Current Filter")
            VStack(alignment: .leading, spacing: 10) {
                if let draftQuery {
                    nameForm(query: draftQuery)
                } else {
                    libraryList
                }
            }
            .padding(14)
        }
        .font(Theme.control)
        .frame(width: 300, alignment: .leading)
        .background(Theme.canvas)
        .background {
            SavedFiltersPopoverWindow { window in
                guard canUse() else { return }
                window.makeKey()
                if store.hasFilter && !library.loadFailed { focus = .saveCurrent }
            }
        }
        .onExitCommand {
            if draftQuery != nil { cancelDraft() }
            else { dismiss() }
        }
    }

    private var libraryList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                guard canUse(), store.hasFilter else { return }
                name = ""
                error = nil
                draftQuery = store.filter
            } label: {
                Label("Save Current Filter…", systemImage: "plus")
            }
            .buttonStyle(FlatButtonStyle(kind: .tinted(Theme.blue), height: 26))
            .accessibilityLabel("Save Current Filter…")
            .disabled(!store.hasFilter || library.loadFailed)
            .focused($focus, equals: .saveCurrent)
            if library.loadFailed {
                errorMessage(SavedFilters.Issue.unavailable.localizedDescription)
            } else if library.filters.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("No saved filters").font(Theme.control.weight(.semibold)).foregroundStyle(Theme.ink)
                    Text("Type a filter, then save it here to use it again.").foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(library.filters) { filter in
                            HStack(spacing: 4) {
                                Button {
                                    guard canUse(), let current = library.filter(named: filter.name) else { return }
                                    apply(current.query)
                                } label: {
                                    Label {
                                        Text(filter.name).lineLimit(1).foregroundStyle(Theme.ink)
                                    } icon: {
                                        Image(systemName: "line.3.horizontal.decrease.circle")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(FlatButtonStyle(kind: .quiet, height: 26))
                                .help(filter.query)
                                .accessibilityLabel(Text(filter.name))
                                Button {
                                    guard canUse() else { return }
                                    error = nil
                                    do { try library.remove(named: filter.name) }
                                    catch { self.error = error.localizedDescription }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(FlatIconButtonStyle())
                                .help("Remove")
                                .accessibilityLabel(Text("Remove \(filter.name)"))
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: CGFloat(min(library.filters.count, 7)) * 28)
            }
            if let error { errorMessage(error) }
            SheetRule()
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    if canUse() { transfer(.importFile) }
                } label: {
                    Label("Import Saved Filters…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(FlatButtonStyle(kind: .quiet, height: 26))
                .accessibilityLabel("Import Saved Filters…")
                .disabled(!transferAvailable || library.loadFailed)
                Button {
                    if canUse() { transfer(.export) }
                } label: {
                    Label("Export Saved Filters…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(FlatButtonStyle(kind: .quiet, height: 26))
                .accessibilityLabel("Export Saved Filters…")
                .disabled(!transferAvailable || library.loadFailed || library.filters.isEmpty)
            }
        }
    }

    private func nameForm(query: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel("Filter")
                Text(verbatim: query).font(Theme.mono).foregroundStyle(Theme.ink)
                    .lineLimit(2).truncationMode(.middle)
            }
            VStack(alignment: .leading, spacing: 5) {
                FieldLabel("Name").accessibilityHidden(true)
                TextField("Filter name", text: $name).lineField(mono: false)
                    .accessibilityLabel("Filter name")
                    .focused($focus, equals: .name)
                    .onAppear {
                        DispatchQueue.main.async { if canUse() { focus = .name } }
                    }
            }
            SheetNote("Saved filters are stored in plain text on this Mac and may appear in backups. Mitten capture files include the active filter text. Avoid using secrets in filters.",
                      systemImage: "lock.open")
            if let error { errorMessage(error) }
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: cancelDraft).keyboardShortcut(.cancelAction)
                    .buttonStyle(FlatButtonStyle(height: 26))
                Button("Save") {
                    guard canUse() else { return }
                    do {
                        try library.save(name: name, query: query)
                        cancelDraft()
                    } catch {
                        self.error = error.localizedDescription
                        focus = .name
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 26))
            }
        }
    }

    private func cancelDraft() {
        draftQuery = nil
        name = ""
        error = nil
        DispatchQueue.main.async { if canUse() { focus = .saveCurrent } }
    }

    private func errorMessage(_ message: String) -> some View {
        SheetNote.problem(message)
    }
}

private struct SavedFiltersPopoverWindow: NSViewRepresentable {
    let didAttach: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowView { WindowView(didAttach: didAttach) }

    func updateNSView(_ view: WindowView, context: Context) { view.didAttach = didAttach }

    final class WindowView: NSView {
        var didAttach: (NSWindow) -> Void

        init(didAttach: @escaping (NSWindow) -> Void) {
            self.didAttach = didAttach
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            // SwiftUI can show a popover while its presenting text field still owns keyboard focus.
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                didAttach(window)
            }
        }
    }
}
