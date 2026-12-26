import AppKit
import UniformTypeIdentifiers

@MainActor
enum CaptureFilePanels {
    /// AppKit opens a panel in the folder the app's last panel showed. Each of these panels sets its
    /// own folder instead: Documents at first, then the folder of the last file chosen in that panel.
    /// A folder another panel visited, such as one inside an app, never carries over.
    enum Folder: String {
        case saveCapture = "SaveCaptureFolder"
        case openCapture = "OpenCaptureFolder"
        case harExport = "HARExportFolder"
        case saveBody = "SaveBodyFolder"
        case importSavedFilters = "ImportSavedFiltersFolder"
        case exportSavedFilters = "ExportSavedFiltersFolder"
    }

    static func directory(for kind: Folder, defaults: UserDefaults = .standard) -> URL {
        if let path = defaults.string(forKey: kind.rawValue), path.hasPrefix("/"),
           let folder = plainFolder(URL(fileURLWithPath: path, isDirectory: true)) {
            return folder
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// Records the folder of a file chosen in a panel of this kind.
    static func remember(_ file: URL, for kind: Folder, defaults: UserDefaults = .standard) {
        defaults.set(file.deletingLastPathComponent().path, forKey: kind.rawValue)
    }

    /// Shows the panel as a sheet on `window` and reports the file chosen, or nil, remembering its folder for
    /// the next panel of this kind.
    static func choose(_ panel: NSSavePanel, for kind: Folder, in window: NSWindow,
                       completion: @escaping (URL?) -> Void) {
        panel.beginSheetModal(for: window) { response in
            completion(chosen(panel, response, for: kind))
        }
    }

    static func choose(_ panel: NSSavePanel, for kind: Folder, in window: NSWindow) async -> URL? {
        chosen(panel, await panel.beginSheetModal(for: window), for: kind)
    }

    private static func chosen(_ panel: NSSavePanel, _ response: NSApplication.ModalResponse, for kind: Folder) -> URL? {
        guard response == .OK, let url = panel.url else { return nil }
        remember(url, for: kind)
        return url
    }

    // The folder with symbolic links resolved, if it exists and neither the remembered path nor
    // the folder it resolves to is inside an app or other package.
    private static func plainFolder(_ url: URL) -> URL? {
        let resolved = url.resolvingSymlinksInPath()
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory), directory.boolValue,
              !insidePackage(url.standardizedFileURL), !insidePackage(resolved) else { return nil }
        return resolved
    }

    private static func insidePackage(_ url: URL) -> Bool {
        var current = url
        while current.path != "/" {
            if (try? current.resourceValues(forKeys: [.isPackageKey]))?.isPackage == true { return true }
            current = current.deletingLastPathComponent()
        }
        return false
    }

    static func openCapture(defaults: UserDefaults = .standard) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.directoryURL = directory(for: .openCapture, defaults: defaults)
        panel.title = "Open Capture"
        panel.message = "Open retained traffic for offline inspection. This replaces the current view without sending requests."
        panel.allowedContentTypes = [UTType(filenameExtension: "mitten"), UTType(filenameExtension: "har")].compactMap { $0 }
        panel.allowsOtherFileTypes = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel
    }

    static func importSavedFilters(defaults: UserDefaults = .standard) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.directoryURL = directory(for: .importSavedFilters, defaults: defaults)
        panel.title = "Import Saved Filters"
        panel.message = "Import adds new names and keeps existing saved filters."
        panel.prompt = "Choose"
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        return panel
    }

    static func exportSavedFilters(defaults: UserDefaults = .standard) -> NSSavePanel {
        let panel = NSSavePanel()
        panel.directoryURL = directory(for: .exportSavedFilters, defaults: defaults)
        panel.title = "Export Saved Filters"
        panel.message = "This plain-text file contains filter names and exact queries. Queries can contain passwords, tokens, or other sensitive text. Store and share it carefully."
        panel.nameFieldStringValue = "Mitten Saved Filters.json"
        panel.allowedContentTypes = [.json]
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        return panel
    }

    static func savedFilterImportSummary(_ proposal: SavedFilters.Import) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = proposal.added > 0 ? "Import Saved Filters?" : "No New Saved Filters"
        alert.informativeText = "To add: \(proposal.added)\nSkipped: \(proposal.alreadyPresent + proposal.namesInUse) (\(proposal.alreadyPresent) already present, \(proposal.namesInUse) names in use)"
        alert.addButton(withTitle: proposal.added > 0 ? "Import" : "OK")
        if proposal.added > 0 { alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}" }
        return alert
    }

    static func saveCapture(named name: String, estimate: (withBodies: Int, withoutBodies: Int), includesHAR: Bool = false,
                            omitsFilter: Bool = false, defaults: UserDefaults = .standard) -> (panel: NSSavePanel, options: SaveCaptureOptions) {
        let panel = NSSavePanel()
        panel.directoryURL = directory(for: .saveCapture, defaults: defaults)
        panel.title = "Save Mitten Capture"
        panel.message = "Saves retained requests, headers, previews, WebSocket messages and notes, including filtered rows. Check the box to include retained HTTP body bytes. Captures can contain passwords, tokens and personal information."
        if omitsFilter {
            panel.message += " The current filter exceeds \(ByteSize.text(CaptureFile.filterLimit)) and will be omitted."
        }
        let filename = name as NSString
        panel.nameFieldStringValue = filename.pathExtension.lowercased() == "har"
            ? filename.deletingPathExtension + ".mitten" : name
        panel.allowedContentTypes = [UTType(filenameExtension: "mitten") ?? .data]
        panel.canCreateDirectories = true
        let options = SaveCaptureOptions(estimate: estimate, includesHAR: includesHAR)
        panel.accessoryView = options.view
        return (panel, options)
    }

    static func saveBody(url: String?, request: BodyRequest, for window: NSWindow,
                         isCurrent: @escaping () -> Bool,
                         defaults: UserDefaults = .standard,
                         beginSheet: @escaping @MainActor (NSSavePanel, NSWindow, @escaping (NSApplication.ModalResponse, URL?) -> Void) -> Void = {
                             panel, window, reply in
                             panel.beginSheetModal(for: window) { response in
                                 reply(response, response == .OK ? panel.url : nil)
                             }
                         },
                         completion: @escaping ((url: URL, mode: BodySaveMode, tags: [String])?) -> Void) {
        let codings = try? BodyDecoder.codings(request.stored.encoding)
        let offersChoice = codings?.isEmpty == false

        func present(_ choice: SaveBodyFormat.Choice) {
            guard isCurrent() else { completion(nil); return }
            let (panel, format) = bodyPanel(url: url, request: request, choice: choice, offersChoice: offersChoice)
            beginSheet(panel, window) { response, destination in
                guard isCurrent() else { completion(nil); return }
                if response == .cancel, let next = format.nextChoice {
                    // The old sheet must finish closing before its replacement opens.
                    DispatchQueue.main.async { present(next) }
                } else if response == .OK, let destination {
                    remember(destination, for: .saveBody, defaults: defaults)
                    completion((destination, choice.mode, panel.tagNames ?? []))
                } else {
                    completion(nil)
                }
            }
        }

        present(.init(mode: codings == nil ? .asCaptured : .decoded, directory: directory(for: .saveBody, defaults: defaults)))
    }

    static func bodyPanel(url: String?, request: BodyRequest, choice: SaveBodyFormat.Choice,
                          offersChoice: Bool) -> (panel: NSSavePanel, format: SaveBodyFormat) {
        let panel = NSSavePanel()
        panel.directoryURL = choice.directory
        panel.title = "Save Body"
        let message: String
        if request.harBody != nil { message = "Save the supplied HAR \(request.side.rawValue) representation." }
        else if request.stored.urlSessionDelivered == true { message = "Save the response bytes delivered by URLSession." }
        else { message = "Save the complete \(request.side.rawValue) body." }
        panel.message = message + " Bodies can contain passwords, tokens and personal data."
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.nameFieldStringValue = choice.editedName ?? BodySaver.suggestedName(url: url, request: request, mode: choice.mode)
        panel.tagNames = choice.tags
        let format = SaveBodyFormat(panel: panel, choice: choice)
        if offersChoice { panel.accessoryView = format.view(encoding: request.stored.encoding ?? "") }
        return (panel, format)
    }

    static func exportHAR(count: Int, includesHAR: Bool = false, defaults: UserDefaults = .standard) -> (panel: NSSavePanel, redact: NSButton) {
        let panel = NSSavePanel()
        panel.directoryURL = directory(for: .harExport, defaults: defaults)
        panel.title = "Export HAR"
        panel.message = "Export \(count) \(count == 1 ? "request" : "requests") from this snapshot. With redaction enabled, Mitten masks query and header values, removes cookies, and includes only complete JSON or form bodies with recognized secrets masked. Turning it off includes retained credentials and text previews, even partial ones. Review the file before sharing."
        if includesHAR { panel.message += " Imported HAR entries are exported without body representations." }
        panel.nameFieldStringValue = "Capture.har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json]
        let redact = NSButton(checkboxWithTitle: "Redact credentials", target: nil, action: nil)
        redact.state = .on
        redact.sizeToFit()
        panel.accessoryView = redact
        return (panel, redact)
    }
}

@MainActor
final class SaveCaptureOptions: NSObject {
    let checkbox = NSButton(checkboxWithTitle: "Include complete bodies", target: nil, action: nil)
    let sizeLabel = NSTextField(labelWithString: "")
    let view: NSStackView
    let estimate: (withBodies: Int, withoutBodies: Int)

    var includesBodies: Bool { checkbox.state == .on }

    init(estimate: (withBodies: Int, withoutBodies: Int), includesHAR: Bool) {
        self.estimate = estimate
        view = NSStackView(views: [checkbox, sizeLabel])
        super.init()
        if includesHAR { checkbox.title = "Include stored bodies and HAR representations" }
        checkbox.state = .on
        checkbox.target = self
        checkbox.action = #selector(updateSize)
        sizeLabel.textColor = .secondaryLabelColor
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = 6
        view.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        updateSize()
    }

    @objc private func updateSize() {
        let bytes = includesBodies ? estimate.withBodies : estimate.withoutBodies
        sizeLabel.stringValue = "Approximate size at panel opening · " + StoredBody.size(bytes)
    }
}

/// Reconfigure the native sheet when the format changes. AppKit only supports setting the file name
/// during configuration. Changing the name in a running panel can discard its extensions.
@MainActor
final class SaveBodyFormat: NSObject {
    struct Choice {
        let mode: BodySaveMode
        let directory: URL?
        var editedName: String? = nil
        var tags: [String]? = nil
    }

    private weak var panel: NSSavePanel?
    private let choice: Choice
    private let initialName: String
    private(set) var nextChoice: Choice?

    init(panel: NSSavePanel, choice: Choice) {
        self.panel = panel
        self.choice = choice
        initialName = panel.nameFieldStringValue
    }

    func view(encoding: String) -> NSView {
        let label = NSTextField(labelWithString: "Format:")
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.addItems(withTitles: ["Decoded", "As captured (\(encoding))"])
        popup.setAccessibilityLabel("Body format")
        popup.selectItem(at: choice.mode == .asCaptured ? 1 : 0)
        popup.target = self
        popup.action = #selector(changed(_:))
        let stack = NSStackView(views: [label, popup])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 16, bottom: 10, right: 16)
        return stack
    }

    @objc private func changed(_ popup: NSPopUpButton) {
        guard let panel else { return }
        let mode: BodySaveMode = popup.indexOfSelectedItem == 1 ? .asCaptured : .decoded
        guard mode != choice.mode else { return }
        let field = panel.nameFieldStringValue
        // The live value is our evidence of an edit. Preserve any edit carried from an earlier sheet.
        let editedName = field == initialName ? choice.editedName : field
        nextChoice = Choice(mode: mode, directory: panel.directoryURL, editedName: editedName, tags: panel.tagNames)
        panel.cancel(nil)
    }
}

extension CaptureFilePanels {
    static func openRedactedReport() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.title = "Open Redacted Report"
        panel.message = "Review a diagnostic report independently of your current traffic."
        panel.allowedContentTypes = [UTType(exportedAs: "com.hedworth.mitten.redacted-report")]
        panel.allowsOtherFileTypes = false
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        return panel
    }

    static func saveRedactedReport() -> NSSavePanel {
        let panel = NSSavePanel()
        panel.title = "Save Redacted Report"
        panel.message = "Save the report you reviewed. Choose a new file name."
        panel.nameFieldStringValue = "Redacted Report.mittenreport"
        panel.allowedContentTypes = [UTType(exportedAs: "com.hedworth.mitten.redacted-report")]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.showsTagField = false
        panel.tagNames = []
        return panel
    }
}
