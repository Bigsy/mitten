import Darwin
import Foundation

/// All destinations are relative to the current user's home. The CLI and
/// skill stay in the signed app so an update in place updates both links.
struct DeveloperTools: Sendable {
    enum Choice: Equatable { case cli, skill, both }

    enum Tool: String, CaseIterable, Sendable {
        case cli, codex, claude, pi, opencode

        var label: String {
            switch self {
            case .cli: "Command line tool"
            case .codex: "Codex"
            case .claude: "Claude Code"
            case .pi: "Pi"
            case .opencode: "OpenCode"
            }
        }

        var folder: String {
            switch self {
            case .cli: ".local/bin"
            case .codex: ".agents/skills"
            case .claude: ".claude/skills"
            case .pi: ".pi/agent/skills"
            case .opencode: ".config/opencode/skills"
            }
        }

        var resource: String {
            self == .cli ? "CLI/mitten" : "AgentSkill/mitten"
        }
    }

    enum State: Equatable {
        case available, installed, conflict, inaccessible, missingResource, translocated
    }

    struct Item: Identifiable, Equatable, Sendable {
        var id: Tool { tools[0] }
        let tools: [Tool]
        let parent: URL
        let state: State
        let suggested: Bool
        var selectedByDefault: Bool { state == .available && suggested }
        var label: String { tools.map(\.label).joined(separator: " & ") }
        var locations: String { tools.map { "~/\($0.folder)/mitten" }.joined(separator: "\n") }
        var shared: Bool { tools.count > 1 }
    }

    struct Report: Sendable {
        let items: [Item]
        let message: String?
    }

    let home: URL
    let resources: URL
    let path: String

    static var current: Self {
        Self(home: FileManager.default.homeDirectoryForCurrentUser,
             resources: Bundle.main.bundleURL.appending(path: "Contents/Resources", directoryHint: .isDirectory),
             path: ProcessInfo.processInfo.environment["PATH"] ?? "")
    }

    var binOnPath: Bool {
        let expected = parent(for: .cli)
        return path.split(separator: ":").contains { entry in
            entry.first == "/" && Self.resolve(URL(fileURLWithPath: String(entry))).path == expected.path
        }
    }

    private func parent(for tool: Tool) -> URL {
        Self.resolve(home.appending(path: tool.folder, directoryHint: .isDirectory))
    }

    // Existing skill roots are often symlinks to the same dotfiles directory.
    // Resolve only the parent, never the final user-owned "mitten" entry.
    private static func resolve(_ folder: URL) -> URL {
        var current = folder
        var suffix: [String] = []
        var info = stat()
        while current.path != "/", lstat(current.path, &info) != 0, errno == ENOENT {
            suffix.append(current.lastPathComponent)
            current.deleteLastPathComponent()
        }
        return suffix.reversed().reduce(current.resolvingSymlinksInPath()) {
            $0.appending(path: $1, directoryHint: .isDirectory)
        }
    }

    private func source(for tool: Tool) -> URL { resources.appending(path: tool.resource) }

    func inspect() -> [Item] {
        // Preserve menu order and group only skills, even if the CLI folder is linked there too.
        var groups: [(folder: URL, tools: [Tool])] = []
        for tool in Tool.allCases {
            let folder = parent(for: tool)
            if tool != .cli, let index = groups.firstIndex(where: { $0.tools.first != .cli && $0.folder.path == folder.path }) {
                groups[index].tools.append(tool)
            } else {
                groups.append((folder, [tool]))
            }
        }
        return groups.map { folder, tools in
            let suggested = tools.contains { tool in
                if tool == .cli { return true }
                let config = home.appending(path: tool.folder).deletingLastPathComponent()
                var directory: ObjCBool = false
                return FileManager.default.fileExists(atPath: config.path, isDirectory: &directory) && directory.boolValue
            }
            return Item(tools: tools, parent: folder, state: inspect(folder, tool: tools[0]), suggested: suggested)
        }
    }

    private func inspect(_ folder: URL, tool: Tool) -> State {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd >= 0 {
            defer { close(fd) }
            let state = linkState(fd, tool: tool)
            if state != .available { return state }
        } else if errno != ENOENT { return .inaccessible }
        if resources.pathComponents.contains("AppTranslocation") { return .translocated }
        let target = source(for: tool)
        let file = tool == .cli ? target : target.appending(path: "SKILL.md")
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              access(file.path, tool == .cli ? X_OK : R_OK) == 0 else { return .missingResource }
        return .available
    }

    private func linkState(_ fd: Int32, tool: Tool, name: String = "mitten") -> State {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            return errno == ENOENT ? .available : .inaccessible
        }
        guard info.st_mode & S_IFMT == S_IFLNK, info.st_uid == getuid() else { return .conflict }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let count = readlinkat(fd, name, &bytes, bytes.count)
        guard count >= 0, count < bytes.count else { return .inaccessible }
        return bytes.prefix(count).elementsEqual(source(for: tool).path.utf8) ? .installed : .conflict
    }

    /// Only mutate a reviewed destination if it still has the expected state.
    /// symlinkat never replaces an existing entry. Uninstall only unlinks the
    /// exact link to this app, leaving parent directories and user files alone.
    private func change(_ item: Item, install: Bool) throws {
        let expected: State = install ? .available : .installed
        guard item.state == expected, inspect().contains(item) else { throw CocoaError(.fileWriteFileExists) }
        if install {
            try FileManager.default.createDirectory(at: item.parent, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let fd = open(item.parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError.current }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(),
              item.tools.allSatisfy({ parent(for: $0).path == item.parent.path }),
              linkState(fd, tool: item.id) == expected else { throw CocoaError(.fileWriteNoPermission) }
        if install {
            guard symlinkat(source(for: item.id).path, fd, "mitten") == 0 else { throw POSIXError.current }
            return
        }

        // A dotfile manager might replace the destination while this panel is
        // open. Move the entry exclusively, then verify what we actually got.
        let staged = ".mitten-uninstall-\(UUID().uuidString)"
        guard renameatx_np(fd, "mitten", fd, staged, UInt32(RENAME_EXCL)) == 0 else { throw POSIXError.current }
        guard linkState(fd, tool: item.id, name: staged) == .installed, unlinkat(fd, staged, 0) == 0 else {
            if renameatx_np(fd, staged, fd, "mitten", UInt32(RENAME_EXCL)) != 0 {
                throw Recovery(path: item.parent.appending(path: staged).path)
            }
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private struct Recovery: Error { let path: String }

    func apply(_ items: [Item], install: Bool) -> Report {
        var changed: [String] = []
        var failed: [String] = []
        var messages: [String] = []
        for item in items {
            do {
                try change(item, install: install)
                changed.append(item.label)
            } catch let recovery as Recovery {
                messages.append("The destination changed. The original entry was preserved at \(recovery.path).")
            } catch { failed.append(item.label) }
        }
        if !changed.isEmpty {
            messages.append((install ? "Installed " : "Removed ") + changed.joined(separator: ", ") + ".")
        }
        if !failed.isEmpty {
            messages.append("Couldn’t change \(failed.joined(separator: ", ")). Check the paths and permissions, then try again.")
        }
        return Report(items: inspect(), message: messages.isEmpty ? nil : messages.joined(separator: " "))
    }
}
