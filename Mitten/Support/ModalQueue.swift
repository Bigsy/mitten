/// The sheets, or the alerts, of one window. One shows at a time. One asked for while another shows, or is
/// still closing, waits for it, in order, instead of replacing it.
struct ModalQueue<Item> {
    /// The item on screen.
    private(set) var current: Item?
    private var waiting: [Item] = []

    /// Nothing is shown or waiting.
    var isEmpty: Bool { current == nil && waiting.isEmpty }

    /// Whether an item that matches is shown or waiting.
    func contains(where matches: (Item) -> Bool) -> Bool {
        current.map(matches) == true || waiting.contains(where: matches)
    }

    /// Shows `item` now if nothing is shown or waiting, else after the items before it.
    mutating func present(_ item: Item) {
        if isEmpty { current = item } else { waiting.append(item) }
    }

    /// The shown item has closed. The next one waits for `advance()`, so the closing one can finish first.
    mutating func dismiss() {
        current = nil
    }

    /// Shows the next waiting item, unless one is already shown.
    mutating func advance() {
        guard current == nil, !waiting.isEmpty else { return }
        current = waiting.removeFirst()
    }
}
