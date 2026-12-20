import Foundation
import XCTest
@testable import Mitten

final class DeveloperToolsTests: XCTestCase {
    private let fm = FileManager.default

    private func fixture() throws -> DeveloperTools {
        let root = try makeTemporaryDirectory(mode: 0o700)
        let home = root.appending(path: "User Files")
        try fm.createDirectory(at: home, withIntermediateDirectories: false)
        return DeveloperTools(home: home, resources: DeveloperTools.current.resources, path: "/usr/bin:/bin")
    }

    private func entry(_ tool: DeveloperTools.Tool, in installer: DeveloperTools) -> URL {
        installer.home.appending(path: tool.folder).appending(path: "mitten")
    }

    func testInspectionIsReadOnlyAndBundledLinksWorkAcrossReinstall() throws {
        let installer = try fixture()
        let initial = installer.inspect()
        XCTAssertEqual(initial.map(\.id), [.cli, .codex, .claude, .pi, .opencode])
        XCTAssertTrue(initial.allSatisfy { $0.state == .available })
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: installer.home.path).isEmpty)
        XCTAssertFalse(installer.binOnPath)
        XCTAssertTrue(DeveloperTools(home: installer.home, resources: installer.resources,
                                     path: installer.home.appending(path: ".local/bin").path + ":/bin").binOnPath)
        let links = installer.apply(initial, install: true).items
        XCTAssertTrue(links.allSatisfy { $0.state == .installed })
        for tool in DeveloperTools.Tool.allCases {
            let url = entry(tool, in: installer)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: url.path), installer.resources.appending(path: tool.resource).path)
            if tool == .cli {
                let task = Process()
                let output = Pipe()
                task.executableURL = url
                task.arguments = ["--help"]
                task.environment = ["PATH": "/usr/bin:/bin", "HOME": installer.home.path]
                task.standardOutput = output
                try task.run()
                let help = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                task.waitUntilExit()
                XCTAssertEqual(task.terminationStatus, 0)
                XCTAssertTrue(help.contains("client plan"))
            } else {
                let skill = try String(contentsOf: url.appending(path: "SKILL.md"), encoding: .utf8)
                XCTAssertTrue(skill.contains("name: mitten"))
                XCTAssertFalse(skill.contains("../../docs/"))
                XCTAssertTrue(fm.fileExists(atPath: url.appending(path: "references/cli.md").path))
            }
        }
        XCTAssertEqual(installer.inspect(), links)
        XCTAssertTrue(installer.apply(links, install: false).items.allSatisfy { $0.state == .available })
        for tool in DeveloperTools.Tool.allCases {
            XCTAssertThrowsError(try fm.destinationOfSymbolicLink(atPath: entry(tool, in: installer).path))
        }
        let cli = try XCTUnwrap(installer.inspect().first)
        let again = installer.apply([cli], install: true)
        XCTAssertEqual(again.items.map(\.state), [.installed, .available, .available, .available, .available])
    }

    func testFreshHomeOnlyDefaultsToCLIAndAllowsManualSkillSelection() throws {
        let installer = try fixture()
        let defaults = installer.inspect().filter(\.selectedByDefault)
        XCTAssertEqual(defaults.map(\.id), [.cli])
        let afterCLI = installer.apply(defaults, install: true).items
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installer.home.path), [".local"])
        XCTAssertTrue(afterCLI.filter(\.selectedByDefault).isEmpty)

        let claude = try XCTUnwrap(afterCLI.first { $0.id == .claude })
        let installed = installer.apply([claude], install: true).items
        XCTAssertEqual(installed.filter { $0.state == .installed }.map(\.id), [.cli, .claude])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installer.home.path).sorted(), [".claude", ".local"])
        XCTAssertTrue(installed.filter(\.selectedByDefault).isEmpty)
    }

    func testOnlyExistingAgentDirectoriesArePreselected() throws {
        let installer = try fixture()
        try fm.createDirectory(at: installer.home.appending(path: ".claude"), withIntermediateDirectories: false)
        try Data().write(to: installer.home.appending(path: ".agents"))
        XCTAssertEqual(installer.inspect().filter(\.selectedByDefault).map(\.id), [.cli, .claude])
    }

    func testPiAndOpenCodeSuggestionsUseTheirOwnConfigurationFolders() throws {
        let installer = try fixture()
        XCTAssertEqual(DeveloperTools.Tool.pi.folder, ".pi/agent/skills")
        XCTAssertEqual(DeveloperTools.Tool.opencode.folder, ".config/opencode/skills")
        for path in [".config", ".pi"] {
            try fm.createDirectory(at: installer.home.appending(path: path), withIntermediateDirectories: true)
        }
        func suggestions() -> [String] {
            installer.inspect().filter { $0.id != .cli && $0.suggested }.map(\.label)
        }
        XCTAssertEqual(suggestions(), [])
        try fm.createDirectory(at: installer.home.appending(path: ".pi/agent"), withIntermediateDirectories: true)
        XCTAssertEqual(suggestions(), ["Pi"])
        try fm.createDirectory(at: installer.home.appending(path: ".config/opencode"), withIntermediateDirectories: true)
        XCTAssertEqual(suggestions(), ["Pi", "OpenCode"])
        let choices = installer.inspect().filter { $0.id == .pi || $0.id == .opencode }
        let installed = installer.apply(choices, install: true).items.filter { $0.state == .installed }
        XCTAssertEqual(installed.map(\.id), [.pi, .opencode])
        XCTAssertTrue(installer.apply(installed, install: false).items.allSatisfy { $0.state == .available })
    }

    func testAllFourAgentsCanShareOneLink() throws {
        let installer = try fixture()
        let shared = installer.home.appending(path: "Shared Skills")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        for tool in DeveloperTools.Tool.allCases where tool != .cli {
            let folder = entry(tool, in: installer).deletingLastPathComponent()
            try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: folder, withDestinationURL: shared)
        }
        let items = installer.inspect()
        XCTAssertEqual(items.count, 2)
        let combined = try XCTUnwrap(items.first(where: \.shared))
        XCTAssertEqual(combined.tools, [.codex, .claude, .pi, .opencode])
        let report = installer.apply([combined], install: true)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), ["mitten"])
        let installed = try XCTUnwrap(report.items.first(where: \.shared))
        XCTAssertEqual(installed.state, .installed)
        _ = installer.apply([installed], install: false)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), [])
    }

    func testTwoAgentsSharingADotfilesFolderGetOneReviewedLink() throws {
        let installer = try fixture()
        let shared = installer.home.appending(path: "Sync/Tools")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        for tool in [DeveloperTools.Tool.codex, .claude] {
            let parent = entry(tool, in: installer).deletingLastPathComponent()
            try fm.createDirectory(at: parent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: parent, withDestinationURL: shared)
        }
        let items = installer.inspect()
        XCTAssertEqual(items.count, 4)
        let combined = try XCTUnwrap(items.first(where: \.shared))
        XCTAssertEqual(combined.tools, [.codex, .claude])
        let installed = try XCTUnwrap(installer.apply([combined], install: true).items.first(where: \.shared))
        XCTAssertEqual(installed.state, .installed)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), ["mitten"])
        _ = installer.apply([installed], install: false)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.path), [])
        XCTAssertTrue(installer.inspect().contains(where: \.shared))
    }

    func testConflictsIncludingDanglingLinksAreNeverReplaced() throws {
        let installer = try fixture()
        let before = installer.inspect()
        for tool in DeveloperTools.Tool.allCases {
            let target = entry(tool, in: installer)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch tool {
            case .cli: try Data("existing".utf8).write(to: target)
            case .codex, .pi: try fm.createDirectory(at: target, withIntermediateDirectories: false)
            case .claude, .opencode: try fm.createSymbolicLink(atPath: target.path, withDestinationPath: "/missing/custom")
            }
        }
        XCTAssertTrue(installer.inspect().allSatisfy { $0.state == .conflict })
        let result = installer.apply(before, install: true)
        XCTAssertTrue(result.items.allSatisfy { $0.state == .conflict })
        _ = installer.apply(result.items, install: false)
        XCTAssertEqual(try Data(contentsOf: entry(.cli, in: installer)), Data("existing".utf8))
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: entry(.codex, in: installer).path).isEmpty)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: entry(.claude, in: installer).path), "/missing/custom")
    }

    func testEditAfterReviewPreventsRemovingAReplacementOrRetargetingAParent() throws {
        let installer = try fixture()
        let links = installer.apply(installer.inspect(), install: true).items
        let cli = entry(.cli, in: installer)
        try fm.removeItem(at: cli)
        try Data("replacement".utf8).write(to: cli)
        let folder = entry(.claude, in: installer).deletingLastPathComponent()
        try fm.moveItem(at: folder, to: installer.home.appending(path: "saved"))
        try fm.createSymbolicLink(at: folder, withDestinationURL: entry(.codex, in: installer).deletingLastPathComponent())
        let stale = installer.apply(links, install: false)
        XCTAssertTrue(stale.items.contains { $0.shared && $0.state == .installed })
        XCTAssertEqual(try Data(contentsOf: cli), Data("replacement".utf8))
        XCTAssertTrue(fm.fileExists(atPath: installer.home.appending(path: "saved/mitten/SKILL.md").path))
    }

    func testMissingBundleAndTranslocatedAppAreNotInstalled() throws {
        let installer = try fixture()
        for (name, expected) in [("Missing", DeveloperTools.State.missingResource), ("AppTranslocation", .translocated)] {
            let absent = DeveloperTools(home: installer.home, resources: installer.home.appending(path: name), path: "")
            let items = absent.inspect()
            XCTAssertTrue(items.allSatisfy { $0.state == expected })
            _ = absent.apply(items, install: true)
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: installer.home.path).isEmpty)
    }
}
