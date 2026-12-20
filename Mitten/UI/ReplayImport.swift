import SwiftUI

enum ImportFormat: CaseIterable {
    case postman, openAPI

    var action: String { self == .postman ? "Open Postman Collection" : "Import OpenAPI" }
    var document: String { self == .postman ? "Postman collection" : "OpenAPI description" }
    var cancelLabel: String { self == .postman ? "Cancel Collection Import" : "Cancel OpenAPI Import" }
    var choosePrompt: String {
        self == .postman ? "Choose a request to replace the current draft." : "Choose an operation to replace the current draft."
    }

    func read(from url: URL) throws -> RequestImport {
        switch self {
        case .postman: try PostmanCollection.read(from: url)
        case .openAPI: try OpenAPIDescription.read(from: url)
        }
    }
}

struct ImportedRequestPicker: View {
    let format: ImportFormat
    let catalog: RequestImport
    let cancel: () -> Void
    let use: (ReplayDraft, RequestImport.ManualURL?) -> Void
    @State private var selection: RequestImport.Entry.ID?

    var body: some View {
        let selected = catalog.entries.first { $0.id == selection }
        let request = selected.flatMap { try? $0.request.get() }
        return SheetScaffold(title: catalog.name, subtitle: format.choosePrompt) {
            List(catalog.entries, selection: $selection) { entry in
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).lineLimit(1)
                    if let context = entry.context {
                        Text(context).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                            .lineLimit(1).truncationMode(.head)
                    }
                    switch entry.request {
                    case .success(let draft):
                        if let reason = entry.manualURL?.reason {
                            Text(reason).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                        } else {
                            Text("\(Text(verbatim: draft.method).foregroundStyle(Theme.method(draft.method)).fontWeight(.semibold)) \(Text(URLStyle.attributed(url: draft.url)))")
                                .font(Theme.meta).lineLimit(1).truncationMode(.middle)
                        }
                    case .failure(let issue):
                        Text(issue.message).font(.system(size: 11)).foregroundStyle(Theme.failure)
                    }
                }
                .padding(.vertical, 4)
                .tag(entry.id)
            }
            .scrollContentBackground(.hidden)
            .accessibilityLabel(Text(format == .postman ? "Collection requests" : "OpenAPI operations"))
            .flatField()
        } footer: {
            Spacer()
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                .buttonStyle(FlatButtonStyle(height: 28))
                .accessibilityLabel(Text(format.cancelLabel))
            Button("Use Request") { if let request { use(request, selected?.manualURL) } }
                .buttonStyle(FlatButtonStyle(kind: .solid(Theme.blue), height: 28))
                .accessibilityLabel("Use Request")
                .disabled(request == nil)
        }
    }
}
