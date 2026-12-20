import CryptoKit
import Darwin
import XCTest
@testable import Mitten

final class SavedRulesTests: XCTestCase {
    private let keys = ScratchRuleKey()
    private let parcel = "bundle:com.example.Parcel"
    private let url = "https://API.Example.test:443/v1/orders?quantity=0&escape=%2F"

    private func supportDirectory() throws -> URL {
        let root = try makeTemporaryDirectory(mode: 0o700)
        return root.appending(path: "Mitten", directoryHint: .isDirectory)
    }

    private func metadata(in support: URL) -> URL {
        support.appending(path: "Rules/rules.v2.json")
    }

    private func breakpoint(app: String, phases: [PausePhase] = [.request]) -> SavedRule {
        SavedRule(app: app, match: .exact(method: "POST", url: url), action: .breakpoint(phases: phases))
    }

    private func document(_ snapshot: SavedMockBodyStore.Snapshot) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any])
    }

    func testRuleGroupsRoundTripWithoutChangingRulesOrDuplicatingBodies() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let initial = try store.bodies.load()
        XCTAssertTrue(try store.groups(in: initial).isEmpty)

        let bytes = Data([0, 255, 2])
        let draft = try store.bodies.makeDraft(reserving: bytes.count, basedOn: initial.revision)
        defer { try? draft.cancel() }
        let reference = try XCTUnwrap(draft.stage { write in
            try write(bytes)
            return (.complete, .readOnly)
        })
        var mock = SavedRule(app: parcel, match: .exact(method: "GET", url: url),
                             action: .mock(reply: .init(status: 503, headers: [], body: nil, bodyFile: reference)))
        mock.enabled = true
        mock.rememberDestination("192.0.2.8:443")
        var limited = SavedRule(anyAppMatch: .pattern(host: "api.example.test", path: "/v1/*"),
                                action: .simulation(.init(mode: .offline, attemptLimit: 3)))
        limited.enabled = true
        limited.updateAttemptSeries(from: nil)
        let stop = breakpoint(app: parcel)
        let rules = [limited, mock, stop]
        let failing = SavedRuleGroup(name: "Failing", memberIDs: [stop.id, mock.id, limited.id])
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        let overlapping = SavedRuleGroup(name: "Basic mock", memberIDs: [mock.id])
        let groups = [failing, healthy, overlapping]
        let saved = try store.save(rules, basedOn: initial, installing: [draft], groups: groups)
        try draft.cancel()
        let json = try document(saved)
        XCTAssertEqual(json["version"] as? Int, 6)
        let records = try XCTUnwrap(json["groups"] as? [[String: Any]])
        XCTAssertEqual(records[0]["memberIDs"] as? [String], failing.memberIDs.map(\.uuidString).sorted())
        XCTAssertEqual(saved.index.ruleCount, rules.count)
        XCTAssertEqual(saved.index.bodies, [reference])
        XCTAssertTrue(saved.index.usesKey)

        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let basis = try reopened.recover()
        XCTAssertEqual(try reopened.groups(in: basis), groups)
        let loaded = try reopened.rules(in: basis)
        XCTAssertEqual(loaded.map(\.id), rules.map(\.id))
        XCTAssertTrue(loaded.allSatisfy { !$0.enabled && $0.attemptSeries == nil })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(loaded), try encoder.encode(rules))

        let renamed = SavedRuleGroup(id: failing.id, name: "Transient failure", memberIDs: [stop.id, limited.id])
        let editedGroups = [renamed, healthy, overlapping]
        let edited = try reopened.save(loaded, basedOn: basis, groups: editedGroups)
        XCTAssertEqual(try reopened.groups(in: edited), editedGroups)
        XCTAssertEqual(try encoder.encode(reopened.rules(in: edited)), try encoder.encode(loaded))
        XCTAssertEqual(edited.index.bodies, [reference])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: support.appending(path: "Rules/Bodies").path),
                       [reference.name])
        var restored = Data()
        try reopened.bodies.read(reference) { restored.append($0) }
        XCTAssertEqual(restored, bytes)

        // Ordinary rule edits/additions/deletions preserve the group library, including a deleted member's ID.
        var changed = loaded[0]
        changed.action = .simulation(.init(mode: .drop, attemptLimit: 2))
        let added = breakpoint(app: parcel)
        let next = [changed, loaded[1], added]
        let updated = try reopened.save(next, basedOn: edited)
        XCTAssertEqual(try reopened.groups(in: updated), editedGroups)
        XCTAssertEqual(try reopened.rules(in: updated).map(\.id), next.map(\.id))
        XCTAssertEqual(updated.index.bodies, [reference])
        XCTAssertTrue(renamed.memberIDs.contains(stop.id))
        XCTAssertTrue(editedGroups.allSatisfy { !$0.memberIDs.contains(added.id) })

        let invalid = SavedRuleGroup(name: "Missing member", memberIDs: [UUID()])
        XCTAssertThrowsError(try reopened.save(next, basedOn: updated, groups: editedGroups + [invalid]))
        let staleRename = SavedRuleGroup(id: renamed.id, name: "Still missing", memberIDs: renamed.memberIDs)
        XCTAssertThrowsError(try reopened.save(next, basedOn: updated, groups: [staleRename, healthy]))
        XCTAssertEqual(try reopened.bodies.load().revision, updated.revision)
        let removed = try reopened.save(next, basedOn: updated, groups: [renamed, healthy])
        XCTAssertEqual(try reopened.groups(in: removed), [renamed, healthy])
        let repaired = SavedRuleGroup(id: renamed.id, name: renamed.name, memberIDs: [limited.id])
        let fixed = try reopened.save(next, basedOn: removed, groups: [repaired, healthy])
        XCTAssertEqual(try reopened.groups(in: fixed), [repaired, healthy])
        let cleared = try reopened.save(next, basedOn: fixed, groups: [])
        XCTAssertTrue(try reopened.groups(in: cleared).isEmpty)
        XCTAssertEqual(try document(cleared)["version"] as? Int, 5)
        XCTAssertEqual(cleared.index.bodies, [reference])
        XCTAssertEqual(try encoder.encode(reopened.rules(in: cleared)), try encoder.encode(next))
    }

    func testGroupVersionRequiresSixAndLastRemovalRestoresEachRuleVersion() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let exact = breakpoint(app: parcel)
        let unlimited = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .simulation(.init(mode: .offline)))
        let origin = try XCTUnwrap(MapRemoteOrigin("https://localhost:41005"))
        let pattern = SavedRule(anyAppMatch: .pattern(host: "*.example.test", path: "/*"), action: .mapRemote(origin: origin))
        let limited = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .simulation(.init(mode: .drop, attemptLimit: 4)))
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        let versions = [[exact], [exact, unlimited], [exact, unlimited, pattern], [exact, unlimited, pattern, limited]]
        for (index, rules) in versions.enumerated() {
            let expected = index + 2
            let before = try store.save(rules, basedOn: store.bodies.load())
            XCTAssertEqual(try document(before)["version"] as? Int, expected)
            XCTAssertNil(try document(before)["groups"])
            XCTAssertTrue(try store.groups(in: before).isEmpty)

            let grouped = try store.save(rules, basedOn: before, groups: [healthy])
            XCTAssertEqual(try document(grouped)["version"] as? Int, 6)
            XCTAssertEqual(try store.groups(in: store.bodies.load()), [healthy])
            var invalid = try document(grouped)
            invalid["version"] = expected
            try JSONSerialization.data(withJSONObject: invalid).write(to: metadata(in: support))
            XCTAssertThrowsError(try store.bodies.load()) {
                XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
            }
            try XCTUnwrap(grouped.data).write(to: metadata(in: support))
            let cleared = try store.save(rules, basedOn: grouped, groups: [])
            XCTAssertEqual(try document(cleared)["version"] as? Int, expected)
            XCTAssertNil(try document(cleared)["groups"])
            XCTAssertTrue(try store.groups(in: store.bodies.load()).isEmpty)
        }

        let groupedWithoutRules = try store.save([], basedOn: store.bodies.load(), groups: [healthy])
        XCTAssertEqual(try document(groupedWithoutRules)["version"] as? Int, 6)
        XCTAssertEqual(try store.groups(in: groupedWithoutRules), [healthy])
        XCTAssertTrue(try store.rules(in: groupedWithoutRules).isEmpty)
        let cleared = try store.save([], basedOn: groupedWithoutRules, groups: [])
        XCTAssertEqual(try document(cleared)["version"] as? Int, 2)
    }

    func testGroupValidationRejectsInvalidNamesIDsCountsAndMalformedMetadata() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let rule = breakpoint(app: parcel)
        let group = SavedRuleGroup(name: "Healthy", memberIDs: [rule.id])
        let saved = try store.save([rule], basedOn: store.bodies.load(), groups: [group])
        let duplicateID = SavedRuleGroup(id: group.id, name: "Other name", memberIDs: [])
        let duplicateName = SavedRuleGroup(name: "healthy", memberIDs: [])
        let tooManyGroups = (0...64).map { SavedRuleGroup(name: "Group \($0)", memberIDs: []) }
        let tooManyMembers = SavedRuleGroup(name: "Large", memberIDs: Set((0...64).map { _ in UUID() }))
        let invalidNames = ["", " Leading", "Trailing ", "New\nline", "Tab\tinside", String(repeating: "é", count: 33)]
        var invalidLibraries = [[group, duplicateID], [group, duplicateName], tooManyGroups, [tooManyMembers]]
        invalidLibraries += invalidNames.map { [SavedRuleGroup(name: $0, memberIDs: [])] }
        for invalid in invalidLibraries {
            XCTAssertThrowsError(try SavedRuleGroup.validate(invalid))
            XCTAssertThrowsError(try store.save([rule], basedOn: saved, groups: invalid))
            XCTAssertEqual(try store.bodies.load().revision, saved.revision)

            // Loading validates each group even if the document was written outside the editor.
            var json = try document(saved)
            json["groups"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(invalid))
            try JSONSerialization.data(withJSONObject: json).write(to: metadata(in: support))
            XCTAssertThrowsError(try store.bodies.load()) {
                XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
            }
            try XCTUnwrap(saved.data).write(to: metadata(in: support))
        }
        let maximumMembers = Set((0..<64).map { _ in UUID() })
        XCTAssertNoThrow(try SavedRuleGroup.validate([SavedRuleGroup(name: String(repeating: "é", count: 32),
                                                                   memberIDs: maximumMembers)]))
        XCTAssertNoThrow(try SavedRuleGroup.validate(Array(tooManyGroups.prefix(64))))

        var json = try document(saved)
        let record = try XCTUnwrap((json["groups"] as? [[String: Any]])?.first)
        var repeatedMember = record
        repeatedMember["memberIDs"] = [rule.id.uuidString, rule.id.uuidString.lowercased()]
        var malformedID = record
        malformedID["id"] = "not-a-uuid"
        var malformedMember = record
        malformedMember["memberIDs"] = ["not-a-uuid"]
        let malformedLibraries: [Any] = [[repeatedMember], [malformedID], [malformedMember], [] as [Any], "invalid", NSNull()]
        for invalidGroups in malformedLibraries {
            json["groups"] = invalidGroups
            try JSONSerialization.data(withJSONObject: json).write(to: metadata(in: support))
            XCTAssertThrowsError(try store.bodies.load()) {
                XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
            }
        }
        json.removeValue(forKey: "groups")
        try JSONSerialization.data(withJSONObject: json).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.bodies.load())
        json["version"] = 2
        json["groups"] = [] as [Any]
        try JSONSerialization.data(withJSONObject: json).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.bodies.load())
        try XCTUnwrap(saved.data).write(to: metadata(in: support))
        XCTAssertEqual(try store.groups(in: store.bodies.load()), [group])
    }

    func testGroupChangesShareRuleRevisionAndRecoverFromUncertainCommit() throws {
        enum Injected: Error { case stopped }
        let support = try supportDirectory()
        var failSync = false
        let store = try SavedRuleStore(supportDirectory: support, keys: keys) { point in
            if failSync && point == .syncCommit { throw Injected.stopped }
        }
        let rule = breakpoint(app: parcel)
        let group = SavedRuleGroup(name: "Failing", memberIDs: [rule.id])
        let saved = try store.save([rule], basedOn: store.bodies.load(), groups: [group])
        let second = try SavedRuleStore(supportDirectory: support, keys: keys)
        let otherBasis = try second.bodies.load()
        let healthy = SavedRuleGroup(name: "Healthy", memberIDs: [])
        let revised = try second.save([rule], basedOn: otherBasis, groups: [group, healthy])
        XCTAssertThrowsError(try store.save([], basedOn: saved)) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .snapshotChanged)
        }
        XCTAssertThrowsError(try store.save([rule], basedOn: saved, groups: [])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .snapshotChanged)
        }
        XCTAssertEqual(try store.groups(in: store.bodies.load()), [group, healthy])

        do {
            let held = try SavedMockBodyFile.support(support).directory("Rules").file("store.lock")
            try held.lock(LOCK_SH | LOCK_NB)
            try withExtendedLifetime(held) {
                XCTAssertThrowsError(try store.save([rule], basedOn: revised, groups: [healthy])) {
                    XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .storageBusy)
                }
                XCTAssertEqual(try store.bodies.load().revision, revised.revision)
            }
        }

        failSync = true
        XCTAssertThrowsError(try store.save([rule], basedOn: revised, groups: [healthy])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .uncertainCommit)
        }
        failSync = false
        let recovered = try store.recover()
        XCTAssertEqual(try store.groups(in: recovered), [healthy])
        XCTAssertEqual(try store.rules(in: recovered).map(\.id), [rule.id])
        XCTAssertNotEqual(recovered.revision, revised.revision)
        XCTAssertThrowsError(try store.save([rule], basedOn: revised, groups: [])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .snapshotChanged)
        }
    }

    func testGroupMetadataStaysReadableButCannotBeRewrittenWithoutUsedKey() throws {
        final class MissingKey: SavedMockBodyKeyProvider {
            func load() -> SymmetricKey? { nil }
            func create() -> SymmetricKey {
                XCTFail("A used key must never be recreated by a group metadata write.")
                return SymmetricKey(size: .bits256)
            }
        }
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let initial = try store.bodies.load()
        let draft = try store.bodies.makeDraft(reserving: 1, basedOn: initial.revision)
        defer { try? draft.cancel() }
        let reference = try XCTUnwrap(draft.stage { write in
            try write(Data([42]))
            return (.complete, .readOnly)
        })
        let mock = SavedRule(app: parcel, match: .exact(method: "GET", url: url),
            action: .mock(reply: .init(status: 200, headers: [], body: nil, bodyFile: reference)))
        let group = SavedRuleGroup(name: "Failing", memberIDs: [mock.id])
        let saved = try store.save([mock], basedOn: initial, installing: [draft], groups: [group])
        try draft.cancel()
        let missing = try SavedRuleStore(supportDirectory: support, keys: MissingKey())
        let readable = try missing.bodies.load()
        XCTAssertEqual(try missing.groups(in: readable), [group])
        XCTAssertEqual(try missing.rules(in: readable).map(\.id), [mock.id])
        XCTAssertThrowsError(try missing.save([mock], basedOn: readable, groups: [])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .missingKey)
        }
        XCTAssertEqual(try missing.bodies.load().revision, saved.revision)

        // Removing a rule and its last body reference does not clear the store's key history or its group membership.
        let removed = try store.save([], basedOn: saved)
        XCTAssertTrue(removed.index.usesKey)
        XCTAssertTrue(removed.index.bodies.isEmpty)
        XCTAssertEqual(try missing.groups(in: missing.bodies.load()), [group])
        XCTAssertThrowsError(try missing.save([], basedOn: removed, groups: [])) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .missingKey)
        }
        XCTAssertEqual(try missing.bodies.load().revision, removed.revision)
    }

    func testRuleConfirmationDistinguishesChangedMockBodyAndSettings() {
        let bodyFile = SavedMockBodyStore.Reference(name: UUID().uuidString, bytes: 3,
                                                   sha256: String(repeating: "a", count: 64), mode: .editable)
        let reply = ResponseMock.Reply(status: 200, headers: [Header("Content-Type", "text/plain")], body: nil,
                                       bodyFile: bodyFile)
        var active = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .mock(reply: reply))
        active.enabled = true
        XCTAssertTrue(SavedRuleConfirmation(saved: active, active: active).isCurrent)

        var saved = active
        let newBody = SavedMockBodyStore.Reference(name: UUID().uuidString, bytes: 3,
                                                 sha256: String(repeating: "b", count: 64), mode: .editable)
        saved.action = .mock(reply: reply.replacingBody(with: newBody))
        let updatedBody = SavedRuleConfirmation(saved: saved, active: active)
        XCTAssertFalse(updatedBody.isCurrent)
        XCTAssertTrue(updatedBody.bodyChanged)
        XCTAssertFalse(updatedBody.actionChanged)

        saved.action = .mock(reply: .init(status: 200, headers: [Header("Content-Type", "text/html")],
                                         body: nil, bodyFile: bodyFile))
        let updatedHeaders = SavedRuleConfirmation(saved: saved, active: active)
        XCTAssertFalse(updatedHeaders.isCurrent)
        XCTAssertTrue(updatedHeaders.actionChanged)
        XCTAssertFalse(updatedHeaders.bodyChanged)
    }

    func testRuleConfirmationDistinguishesMatchSpellingScopeAndEnabledIntent() {
        let action = SavedRule.Action.breakpoint(phases: [.request, .response])
        let composed = "https://api.parcel.test/v1/caf\u{00e9}"
        let decomposed = "https://api.parcel.test/v1/cafe\u{0301}"
        var active = SavedRule(anyAppMatch: .exact(method: "GET", url: composed), action: action)
        active.enabled = true

        var saved = active
        saved.match = .exact(method: "GET", url: decomposed)
        let updated = SavedRuleConfirmation(saved: saved, active: active)
        XCTAssertFalse(updated.isCurrent)
        XCTAssertTrue(updated.matchChanged)

        saved = SavedRule(id: active.id, executablePath: "/usr/bin/curl", match: active.match, action: action)
        saved.enabled = true
        let updatedScope = SavedRuleConfirmation(saved: saved, active: active)
        XCTAssertFalse(updatedScope.isCurrent)
        XCTAssertTrue(updatedScope.scopeChanged)

        saved = active
        saved.enabled = false
        XCTAssertFalse(SavedRuleConfirmation(saved: saved, active: active).isCurrent)
    }

    func testFailureSeriesTracksSemanticSettingsAndEnabledIntent() throws {
        let action = SavedRule.Action.simulation(.init(mode: .offline, attemptLimit: 3))
        var original = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: action)
        original.enabled = true
        original.updateAttemptSeries(from: nil)
        let series = try XCTUnwrap(original.attemptSeries)

        var identical = SavedRule(id: original.id, anyAppMatch: original.match, action: action)
        identical.enabled = true
        identical.updateAttemptSeries(from: original)
        XCTAssertEqual(identical.attemptSeries, series)
        XCTAssertTrue(SavedRuleConfirmation(saved: identical, active: original).isCurrent)

        var changedScope = SavedRule(id: original.id, executablePath: "/usr/bin/curl", match: original.match, action: action)
        changedScope.enabled = true
        changedScope.updateAttemptSeries(from: original)
        XCTAssertNotNil(changedScope.attemptSeries)
        XCTAssertNotEqual(changedScope.attemptSeries, series)

        var changedMatch = original
        changedMatch.match = .exact(method: "POST", url: url)
        changedMatch.updateAttemptSeries(from: original)
        XCTAssertNotEqual(changedMatch.attemptSeries, series)

        var changedEffect = original
        changedEffect.action = .simulation(.init(mode: .drop, attemptLimit: 3))
        changedEffect.updateAttemptSeries(from: original)
        XCTAssertNotEqual(changedEffect.attemptSeries, series)

        var disabled = original
        disabled.enabled = false
        disabled.updateAttemptSeries(from: original)
        XCTAssertNil(disabled.attemptSeries)
        var reenabled = disabled
        reenabled.enabled = true
        reenabled.updateAttemptSeries(from: disabled)
        XCTAssertNotNil(reenabled.attemptSeries)
        XCTAssertNotEqual(reenabled.attemptSeries, series)

        var unlimited = original
        unlimited.action = .simulation(.init(mode: .offline))
        unlimited.updateAttemptSeries(from: original)
        XCTAssertNil(unlimited.attemptSeries)
    }

    func testOrderAndIDsSurviveRelaunchUnderEquivalentAppIdentities() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        XCTAssertTrue(try store.rules(in: store.bodies.load()).isEmpty)

        let originalApp = AppIdentity.compute(path: "/Applications/Parcel.app/Contents/MacOS/Parcel",
                                              bundleIdentifier: { _ in "com.example.Parcel" }, displayName: { _ in nil })
        let laterHelper = AppIdentity.compute(path: "/Other/Parcel.app/Contents/Helpers/Parcel Helper.app/Contents/MacOS/Helper",
                                              bundleIdentifier: { $0 == "/Other/Parcel.app" ? "com.example.Parcel" : nil },
                                              displayName: { _ in nil })
        let fixturePath = try XCTUnwrap(AppIdentity.canonical(support.deletingLastPathComponent().path))
        let fixtureDirectory = URL(filePath: fixturePath, directoryHint: .isDirectory)
        let executable = fixtureDirectory.appending(path: "parcel-cli")
        try Data().write(to: executable)
        let alias = fixtureDirectory.appending(path: "parcel-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: executable)
        func resolveTool(_ url: URL, pid: Int32) throws -> TargetLabel {
            let path = try XCTUnwrap(AppIdentity.canonical(url.path))
            let app = AppIdentity.compute(path: path, bundleIdentifier: { _ in nil }, displayName: { _ in nil })
            return TargetLabel(name: app.name, pid: pid, appIdentity: app.identity, path: path)
        }
        let originalTool = try resolveTool(executable, pid: 101)
        XCTAssertEqual(originalTool.appIdentity, "path:\(executable.path)")

        let first = breakpoint(app: originalApp.identity)
        let standalone = breakpoint(app: try XCTUnwrap(originalTool.appIdentity))
        var second = breakpoint(app: originalApp.identity, phases: [.response])
        try store.save([first, standalone, second], basedOn: store.bodies.load())

        let relaunched = try SavedRuleStore(supportDirectory: support, keys: keys)
        let loaded = try relaunched.rules(in: relaunched.bodies.load())
        let laterTool = try resolveTool(alias, pid: 901)
        XCTAssertEqual(loaded.map(\.id), [first.id, standalone.id, second.id])
        XCTAssertEqual(loaded.filter { $0.app == laterHelper.identity }.map(\.id), [first.id, second.id])
        XCTAssertEqual(loaded.filter { $0.app == laterTool.appIdentity }.map(\.id), [standalone.id])

        second.match = .exact(method: "GET", url: url)
        try relaunched.save([second, standalone, first], basedOn: relaunched.bodies.load())
        XCTAssertEqual(try store.rules(in: store.bodies.load()).map(\.id), [second.id, standalone.id, first.id])
    }

    func testExactMatchPreservesUTF8AndURLSpelling() throws {
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let variants = [
            url,
            "https://api.example.test/v1/orders?escape=%2f&quantity=0",
            url + "&name=caf\u{00e9}",
            url + "&name=cafe\u{0301}",
        ]
        let rules = variants.map {
            SavedRule(app: parcel, match: .exact(method: "pOsT", url: $0), action: .breakpoint(phases: [.request]))
        }
        try store.save(rules, basedOn: store.bodies.load())
        let loaded = try store.rules(in: store.bodies.load())
        XCTAssertEqual(loaded.count, variants.count)
        for (rule, original) in zip(loaded, variants) {
            guard case .exact(let method, let restoredURL) = rule.match else { return XCTFail("Expected an exact match") }
            XCTAssertEqual(Array(method.utf8), Array("pOsT".utf8))
            XCTAssertEqual(Data(restoredURL.utf8), Data(original.utf8))
        }
    }

    func testPatternAndActionVariantsRoundTrip() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let headers = [Header("Set-Cookie", "first=1"), Header("Set-Cookie", "second=2")]
        let body = "cafe\u{0301}\n"
        let reply = ResponseMock.Reply(status: 500, headers: headers, body: body)
        var mock = SavedRule(app: parcel, match: .pattern(host: "api.example.test", path: "/v1/a%2F*"), action: .mock(reply: reply))
        let phases: [[PausePhase]] = [[.request], [.response], [.request, .response]]
        let breaks = phases.map {
            SavedRule(app: parcel, match: .pattern(method: "GET", scheme: .https, host: "[2001:db8::1]", port: 8443, path: "/v1/b"),
                      action: .breakpoint(phases: $0))
        }
        // Save through the production codec, keeping the mock body's exact UTF-8 bytes in its file.
        let initial = try store.bodies.load()
        let draft = try store.bodies.makeDraft(reserving: body.utf8.count, basedOn: initial.revision)
        defer { try? draft.cancel() }
        let staged = try draft.stage { write in
            try write(Data(body.utf8))
            return (.complete, .editable)
        }
        mock.action = .mock(reply: reply.replacingBody(with: staged))
        let saved = try store.save([mock] + breaks, basedOn: initial, installing: [draft])
        XCTAssertTrue(saved.index.usesKey)
        let loaded = try store.rules(in: store.bodies.load())
        XCTAssertEqual(loaded.count, 4)
        let restoredMock = try XCTUnwrap(loaded.first)
        guard case .pattern(let method, let scheme, let host, let port, let path) = restoredMock.match,
              case .mock(let restoredReply) = restoredMock.action else { return XCTFail("Expected a mock pattern") }
        XCTAssertNil(method)
        XCTAssertNil(scheme)
        XCTAssertNil(port)
        XCTAssertEqual(host, "api.example.test")
        XCTAssertEqual(path, "/v1/a%2F*")
        XCTAssertEqual(restoredReply.status, 500)
        XCTAssertNil(restoredReply.delayMs)
        XCTAssertEqual(restoredReply.headers, headers)
        XCTAssertNil(restoredReply.body)
        let reference = try XCTUnwrap(restoredReply.bodyFile)
        var restored = Data()
        try store.bodies.read(reference) { restored.append($0) }
        XCTAssertEqual(restored, Data(body.utf8))

        for (rule, expectedPhases) in zip(loaded.dropFirst(), phases) {
            guard case .pattern(let method, let scheme, let host, let port, let path) = rule.match,
                  case .breakpoint(let restoredPhases) = rule.action else { return XCTFail("Expected a breakpoint pattern") }
            XCTAssertEqual(method, "GET")
            XCTAssertEqual(scheme, .https)
            XCTAssertEqual(host, "[2001:db8::1]")
            XCTAssertEqual(port, 8443)
            XCTAssertEqual(path, "/v1/b")
            XCTAssertEqual(restoredPhases, expectedPhases)
        }
    }

    func testSharedHostPatternVectors() throws {
        struct Fixture: Decodable {
            struct Host: Decodable {
                let host: String
                let valid: Bool
            }
            struct ExactURL: Decodable {
                let url: String
                let valid: Bool
            }
            struct Path: Decodable {
                let path: String
                let valid: Bool
            }
            struct Rule: Decodable {
                struct Match: Decodable {
                    let method: String?
                    let url: String?
                    let host: String?
                    let port: Int?
                    let path: String?
                }
                let id: String
                let match: Match
            }
            struct Request: Decodable {
                let url: String
                let matches: [String]
                let winner: String?
            }
            let hosts: [Host]
            let exactURLs: [ExactURL]
            let paths: [Path]
            let rules: [Rule]
            let requests: [Request]
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Vectors/rule-host-patterns.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let snapshot = try store.bodies.load()
        let wildcard = SavedRule(anyAppMatch: .pattern(host: "*.example.test", path: "/v1/*"),
                                 action: .breakpoint(phases: [.response]))
        for row in fixture.hosts {
            var rule = wildcard
            rule.match = .pattern(host: row.host, path: "/v1/*")
            if row.valid {
                XCTAssertNoThrow(try store.save([rule], basedOn: store.bodies.load()), row.host)
            } else {
                XCTAssertThrowsError(try store.save([rule], basedOn: store.bodies.load()), row.host)
            }
        }
        XCTAssertTrue(try store.rules(in: store.bodies.load()).first?.isAnyApp == true)
        XCTAssertTrue(try store.rules(in: snapshot).isEmpty)

        for row in fixture.exactURLs {
            let draft = RuleMatchDraft(.exact(method: "GET", url: row.url))
            if row.valid {
                XCTAssertTrue(try draft.savedMatch().matchesExactly(method: "GET", url: row.url), row.url)
            } else {
                XCTAssertThrowsError(try draft.savedMatch(), row.url)
            }
        }
        for row in fixture.paths {
            var draft = RuleMatchDraft(wildcard.match)
            draft.path = row.path
            if row.valid {
                XCTAssertNoThrow(try draft.savedMatch(), row.path)
            } else {
                XCTAssertThrowsError(try draft.savedMatch(), row.path)
            }
        }

        let rules = try fixture.rules.map { row in
            let match = row.match
            let saved: SavedRule.Match = if let url = match.url {
                .exact(method: try XCTUnwrap(match.method), url: url)
            } else {
                .pattern(method: match.method, host: try XCTUnwrap(match.host), port: match.port,
                         path: try XCTUnwrap(match.path))
            }
            return (id: row.id, match: saved)
        }
        for row in fixture.requests {
            let matches = rules.filter { $0.match.matches(method: "GET", url: row.url) }
            XCTAssertEqual(matches.map(\.id), row.matches, row.url)
            XCTAssertEqual(matches.max { $0.match.priority < $1.match.priority }?.id, row.winner, row.url)
        }

        var draft = RuleMatchDraft(wildcard.match)
        draft.host = "*.EXAMPLE.TEST."
        guard case .pattern(_, _, let host, _, _) = try draft.savedMatch() else {
            return XCTFail("Expected a wildcard pattern")
        }
        XCTAssertEqual(host, "*.example.test")
    }

    func testAPreReleaseVersionOneFileIsIgnoredAndLeftInPlace() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        // Builds before v0.1.0 wrote rules.v1.json. Mitten no longer reads, migrates or removes it.
        let v1 = metadata(in: support).deletingLastPathComponent().appending(path: "rules.v1.json")
        struct Legacy: Encodable { let version = 1; let rules: [SavedRule] }
        let legacy = try JSONEncoder().encode(Legacy(rules: [breakpoint(app: parcel)]))
        try legacy.write(to: v1)
        XCTAssertTrue(try store.rules(in: store.recover()).isEmpty)
        let rule = breakpoint(app: parcel, phases: [.response])
        try store.save([rule], basedOn: store.bodies.load())
        let relaunched = try SavedRuleStore(supportDirectory: support, keys: keys)
        XCTAssertEqual(try relaunched.rules(in: relaunched.recover()).map(\.id), [rule.id])
        XCTAssertEqual(try Data(contentsOf: v1), legacy)
    }

    func testScopedMockDelaySurvivesDraftAndReload() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let match = SavedRule.Match.exact(method: "POST", url: "http://localhost:8787/v1/orders")
        let rule = SavedRule(app: parcel, localhostPort: 8787, match: match,
                             action: .mock(reply: .init(status: 500, headers: [], body: "")))
        var editor = try SavedMockDraft(rule: rule, appTitle: "Parcel")
        XCTAssertEqual(editor.delay, "")
        for valid in ["", "0", "100", "5000"] {
            editor.delay = valid
            XCTAssertNoThrow(try editor.savedRule())
        }
        for invalid in ["-1", "1", "99", "5001", "100.5", "no", " 2000"] {
            editor.delay = invalid
            XCTAssertThrowsError(try editor.savedRule(), invalid)
        }
        editor.delay = "2000"
        editor.body = "edited text"
        let edited = try editor.savedRule()
        let reply = try XCTUnwrap(edited.action.mockReply)
        XCTAssertEqual(reply.body, editor.body)
        XCTAssertEqual(try JSONDecoder().decode(ResponseMock.Reply.self, from: JSONEncoder().encode(reply)).delayMs, 2000)

        let bytes = Data(editor.body.utf8)
        let snapshot = try store.bodies.load()
        let draft = try store.bodies.makeDraft(reserving: bytes.count, basedOn: snapshot.revision)
        defer { try? draft.cancel() }
        let reference = try draft.stage { write in
            try write(bytes)
            return (.complete, .readOnly)
        }
        var fileRule = edited
        fileRule.enabled = true
        fileRule.action = .mock(reply: reply.replacingBody(with: try XCTUnwrap(reference)))
        try store.save([fileRule], basedOn: snapshot, installing: [draft])

        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let reloaded = try XCTUnwrap(reopened.rules(in: reopened.bodies.load()).first)
        XCTAssertFalse(reloaded.enabled)
        var fileEditor = try SavedMockDraft(rule: reloaded, appTitle: "Parcel")
        XCTAssertTrue(fileEditor.isReadOnly)
        XCTAssertEqual(fileEditor.delay, "2000")
        fileEditor.delay = "5000"
        let fileReply = try XCTUnwrap(fileEditor.savedRule().action.mockReply)
        XCTAssertEqual(fileReply.bodyFile, reference)
        XCTAssertEqual(fileReply.delayMs, 5000)
        XCTAssertEqual(fileReply.replacingBody(with: nil).delayMs, 5000)

        let unscoped = SavedRule(app: parcel, match: match, action: fileRule.action)
        XCTAssertNoThrow(try store.save([unscoped], basedOn: store.bodies.load()))
    }

    func testRemoteMockDelayPersistsInEveryExistingScopeAndMatcher() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let snapshot = try store.bodies.load()
        var drafts: [SavedMockBodyStore.Draft] = []
        defer { for draft in drafts { try? draft.cancel() } }
        let matches: [SavedRule.Match] = [
            .exact(method: "POST", url: "https://api.example.test/orders?escape=%2F"),
            .pattern(method: "POST", scheme: .https, host: "*.example.test", port: 443, path: "/orders*")
        ]
        var rules: [SavedRule] = []
        for match in matches {
            let reply = ResponseMock.Reply(status: 569, headers: [], body: "saved")
            let candidates = [SavedRule(app: parcel, match: match, action: .mock(reply: reply)),
                              SavedRule(anyAppMatch: match, action: .mock(reply: reply)),
                              SavedRule(executablePath: "/opt/parcel", match: match, action: .mock(reply: reply))]
            for original in candidates {
                var draft = try SavedMockDraft(rule: original, appTitle: "Parcel")
                for value in ["", "0", "100", "2000", "5000"] {
                    draft.delay = value
                    let expected = Int(value).flatMap { $0 == 0 ? nil : $0 }
                    XCTAssertEqual(try draft.savedRule().action.mockReply?.delayMs, expected, value)
                }
                for invalid in ["99", "5001", "100.5"] {
                    draft.delay = invalid
                    XCTAssertThrowsError(try draft.savedRule(), invalid)
                }
                draft.delay = ["", "0", "100", "2000", "5000", ""][rules.count]
                draft.enabled = true
                var saved = try draft.savedRule()
                XCTAssertEqual(saved.scope, original.scope)
                XCTAssertEqual(saved.app, original.app)
                XCTAssertEqual(saved.executablePath, original.executablePath)
                XCTAssertEqual(try encoder.encode(saved.match), try encoder.encode(original.match))
                let bodyDraft = try store.bodies.makeDraft(reserving: 5, basedOn: snapshot.revision)
                drafts.append(bodyDraft)
                let reference = try bodyDraft.stage { write in
                    try write(Data("saved".utf8))
                    return (.complete, original.isWebScoped ? .readOnly : .editable)
                }
                saved.action = .mock(reply: try XCTUnwrap(saved.action.mockReply).replacingBody(with: reference))
                rules.append(saved)
            }
        }
        try store.save(rules, basedOn: snapshot, installing: drafts)
        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let restored = try reopened.rules(in: reopened.recover())
        XCTAssertEqual(restored.map(\.id), rules.map(\.id))
        XCTAssertTrue(restored.allSatisfy { !$0.enabled })
        XCTAssertEqual(restored.map { $0.action.mockReply?.delayMs }, rules.map { $0.action.mockReply?.delayMs })
        XCTAssertEqual(restored.map { $0.action.mockReply?.delayMs }, [nil, nil, 100, 2000, 5000, nil])
        XCTAssertEqual(restored.map(\.scope), rules.map(\.scope))
        XCTAssertEqual(try encoder.encode(restored.map(\.match)), try encoder.encode(rules.map(\.match)))
    }

    func testMapRemoteOriginValidationAndDisabledRelaunchWithoutKey() throws {
        XCTAssertEqual(MapRemoteOrigin("https://LOCALHOST.:0443/")?.url, "https://localhost")
        XCTAssertEqual(MapRemoteOrigin("http://[2001:0DB8::0001]:8080/")?.url, "http://[2001:db8::1]:8080")
        for invalid in ["ftp://localhost", "https://user@localhost", "http://localhost/private",
                        "http://localhost?", "http://localhost/#", "http://localhost:000",
                        "http://localhost:65536", "http://[fe80::1%25en0]", "http://-localhost", "http://127.1"] {
            XCTAssertNil(MapRemoteOrigin(invalid), invalid)
        }
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let match = SavedRule.Match.exact(method: "POST", url: "http://127.0.0.1:31005/v1/a%2Fb?")
        let origin = try XCTUnwrap(MapRemoteOrigin("https://localhost:41005"))
        var rule = SavedRule(app: parcel, localhostPort: 31005, match: match, action: .mapRemote(origin: origin))
        rule.enabled = true
        let saved = try store.save([breakpoint(app: parcel), rule], basedOn: store.bodies.load())
        XCTAssertFalse(saved.index.usesKey)
        XCTAssertTrue(saved.index.bodies.isEmpty)

        let relaunched = try SavedRuleStore(supportDirectory: support, keys: keys)
        let restored = try XCTUnwrap(relaunched.rules(in: relaunched.recover()).last)
        XCTAssertEqual(restored.id, rule.id)
        XCTAssertFalse(restored.enabled)
        guard case .mapRemote(let restoredOrigin, let path) = restored.action else { return XCTFail("Expected Map Remote") }
        XCTAssertEqual(restoredOrigin, origin)
        XCTAssertNil(path)

        let noOp = try XCTUnwrap(MapRemoteOrigin("http://127.0.0.1:31005/"))
        rule.action = .mapRemote(origin: noOp)
        XCTAssertThrowsError(try relaunched.save([rule], basedOn: relaunched.bodies.load()))
        let remoteSource = SavedRule(app: parcel, match: match, action: .mapRemote(origin: origin))
        XCTAssertThrowsError(try relaunched.save([remoteSource], basedOn: relaunched.bodies.load()))
        XCTAssertEqual(try relaunched.rules(in: relaunched.bodies.load()).last?.id, restored.id)
    }

    func testMapRemoteLegacyV2AndPathRulesKeepIDsOrderAndDisabledState() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let legacyID = UUID()
        let legacy = """
        {"version":2,"usesKey":false,"rules":[{"id":"\(legacyID)","app":"\(parcel)","localhostPort":31005,
        "match":{"exact":{"method":"POST","url":"http://localhost:31005/orders?"}},
        "action":{"mapRemote":{"origin":"https://localhost:41005"}},"cachedAddresses":[]}]}
        """
        try Data(legacy.utf8).write(to: metadata(in: support))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadata(in: support).path)
        let snapshot = try store.recover()
        let originOnly = try XCTUnwrap(store.rules(in: snapshot).first)
        guard case .mapRemote(let origin, nil) = originOnly.action else { return XCTFail("Expected the old origin-only action") }
        XCTAssertEqual(originOnly.id, legacyID)
        XCTAssertFalse(originOnly.enabled)

        let escaped = try XCTUnwrap(MapRemotePath("/dev/a%2Fb/%3f/%23/%25/%C3%A9//"))
        let root = try XCTUnwrap(MapRemotePath("/"))
        let paths = [escaped, root]
        let rules = paths.map { path in
            var rule = SavedRule(app: parcel, localhostPort: 31005, match: originOnly.match,
                                 action: .mapRemote(origin: origin, destinationPath: path))
            rule.enabled = true
            return rule
        }
        let ordered = [rules[0], originOnly, rules[1]]
        let saved = try store.save(ordered, basedOn: snapshot)
        XCTAssertFalse(saved.index.usesKey)
        let relaunched = try SavedRuleStore(supportDirectory: support, keys: keys)
        let restored = try relaunched.rules(in: relaunched.recover())
        XCTAssertEqual(restored.map(\.id), ordered.map(\.id))
        for (rule, expected) in zip(restored, [escaped, nil, root]) {
            guard case .mapRemote(let actualOrigin, let path) = rule.action else { return XCTFail("Expected Map Remote") }
            XCTAssertEqual(actualOrigin, origin)
            XCTAssertEqual(path, expected)
            XCTAssertFalse(rule.enabled)
        }
    }

    func testPatternMapRemoteRejectsDestinationOverlapRegardlessOfPathOrMethod() throws {
        let destination = try XCTUnwrap(MapRemoteOrigin("https://DEV.API.Example.test.:0443/"))
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let action = SavedRule.Action.mapRemote(origin: destination, destinationPath: try XCTUnwrap(MapRemotePath("/elsewhere")))
        let overlapping: [SavedRule.Match] = [
            .pattern(host: "dev.api.example.test", path: "/unrelated"),
            .pattern(method: "POST", scheme: .https, host: "dev.api.example.test", port: 443, path: "/orders/*"),
            .pattern(host: "*.example.test", path: "/"),
            .pattern(method: "GET", host: "*.api.example.test", port: 443, path: "/unrelated/*")
        ]
        for match in overlapping {
            XCTAssertThrowsError(try MapRemoteOrigin.validate(match: match, port: nil, destination: destination))
            let rule = SavedRule(anyAppMatch: match, action: action)
            XCTAssertThrowsError(try store.save([rule], basedOn: store.bodies.load()))
        }

        let disjoint: [SavedRule.Match] = [
            .pattern(host: "api.example.test", path: "/*"),
            .pattern(host: "*.dev.api.example.test", path: "/*"), // The wildcard excludes the apex.
            .pattern(host: "*.other.example.test", path: "/*"),
            .pattern(scheme: .http, host: "*.example.test", port: 443, path: "/*"),
            .pattern(host: "*.example.test", port: 8443, path: "/*")
        ]
        for match in disjoint {
            XCTAssertNoThrow(try MapRemoteOrigin.validate(match: match, port: nil, destination: destination))
        }
        let nonDefault = try XCTUnwrap(MapRemoteOrigin("https://dev.api.example.test:8443"))
        XCTAssertNoThrow(try MapRemoteOrigin.validate(match: .pattern(host: "*.example.test", path: "/*"),
                                                      port: nil, destination: nonDefault))
        XCTAssertThrowsError(try MapRemoteOrigin.validate(match: .pattern(host: "*.example.test", port: 8443, path: "/*"),
                                                          port: nil, destination: nonDefault))
        let ipv6 = try XCTUnwrap(MapRemoteOrigin("http://[2001:0DB8::0001]"))
        XCTAssertThrowsError(try MapRemoteOrigin.validate(match: .pattern(host: "[2001:db8::1]", path: "/"),
                                                          port: nil, destination: ipv6))
        let ipv4 = try XCTUnwrap(MapRemoteOrigin("http://127.0.0.1"))
        XCTAssertNoThrow(try MapRemoteOrigin.validate(match: .pattern(host: "*.0.0.1", path: "/*"),
                                                      port: nil, destination: ipv4))
    }

    func testPatternMapRemoteValidatesMatchFieldsAndLocalhostScope() throws {
        let destination = try XCTUnwrap(MapRemoteOrigin("https://localhost:41005"))
        let action = SavedRule.Action.mapRemote(origin: destination)
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let badMatches: [SavedRule.Match] = [
            .pattern(method: "CoNnEcT", host: "api.example.test", path: "/*"),
            .pattern(method: "GE T", host: "api.example.test", path: "/*"),
            .pattern(method: "", host: "api.example.test", path: "/*"),
            .pattern(method: String(repeating: "X", count: MessageLimits.method + 1), host: "api.example.test", path: "/*"),
            .pattern(host: "API.Example.Test", path: "/*"),
            .pattern(host: "*.127.0.0.1", path: "/*"),
            .pattern(host: "api.example.test", port: 0, path: "/*"),
            .pattern(host: "api.example.test", port: 65536, path: "/*"),
            .pattern(host: "api.example.test", path: "/a b"),
            .pattern(host: "api.example.test", path: "/a?b"),
            .pattern(host: "api.example.test", path: "/a*b"),
            .pattern(host: "api.example.test", path: "/" + String(repeating: "a", count: MessageLimits.url))
        ]
        for match in badMatches {
            XCTAssertThrowsError(try MapRemoteOrigin.validate(match: match, port: nil, destination: destination)) {
                XCTAssertNotNil($0 as? ReplayProblem)
            }
            let rule = SavedRule(anyAppMatch: match, action: action)
            XCTAssertThrowsError(try store.save([rule], basedOn: store.bodies.load()))
        }
        for match in [SavedRule.Match.pattern(host: "localhost", path: "/*"),
                      .pattern(host: "localhost", port: 80, path: "/*")] {
            let rule = SavedRule(app: parcel, localhostPort: 31005, match: match, action: action)
            XCTAssertThrowsError(try store.save([rule], basedOn: store.bodies.load()))
        }
        let localMatch = SavedRule.Match.pattern(host: "localhost", port: 31005, path: "/v1/*")
        let valid = SavedRule(app: parcel, localhostPort: 31005, match: localMatch, action: action)
        XCTAssertNoThrow(try store.save([valid], basedOn: store.bodies.load()))
        let unscoped = SavedRule(app: parcel, match: localMatch, action: action)
        XCTAssertThrowsError(try store.save([unscoped], basedOn: store.bodies.load()))
        var cached = SavedRule(app: parcel, localhostPort: 31005, match: localMatch,
                               action: .mock(reply: .init(status: 200, headers: [], body: "")))
        cached.rememberDestination("127.0.0.1:31005")
        cached.action = action
        XCTAssertThrowsError(try store.save([cached], basedOn: store.bodies.load()))
        XCTAssertEqual(try store.rules(in: store.bodies.load()).map(\.id), [valid.id])

        let boundary = SavedRule.Match.pattern(method: String(repeating: "X", count: MessageLimits.method),
                                               host: "my_host.example", path: "/" + String(repeating: "é", count: (MessageLimits.url - 2) / 2) + "*")
        XCTAssertNoThrow(try MapRemoteOrigin.validate(match: boundary, port: nil, destination: destination))
    }

    func testPatternMapRemoteUsesVersionFourAndRestoresAllScopesDisabled() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let destination = try XCTUnwrap(MapRemoteOrigin("https://localhost:41005"))
        let destinationPath = try XCTUnwrap(MapRemotePath("/dev/a%2Fb"))
        let action = SavedRule.Action.mapRemote(origin: destination, destinationPath: destinationPath)
        let exact = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: action)
        let simulation = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .simulation(.init(mode: .offline)))
        var patterns = [
            SavedRule(anyAppMatch: .pattern(host: "*.example.test", path: "/*"), action: action),
            SavedRule(executablePath: "/usr/bin/curl", match: .pattern(method: "POST", scheme: .https,
                      host: "api.example.test", path: "/orders"), action: .mapRemote(origin: destination)),
            SavedRule(app: parcel, localhostPort: 31005, match: .pattern(host: "localhost", port: 31005,
                      path: "/v1/*"), action: action)
        ]
        for index in patterns.indices { patterns[index].enabled = true }

        func document(_ snapshot: SavedMockBodyStore.Snapshot) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any])
        }
        let legacy = try store.save([exact], basedOn: store.bodies.load())
        XCTAssertEqual(try document(legacy)["version"] as? Int, 2)
        let hybrid = try store.save([exact, simulation], basedOn: legacy)
        XCTAssertEqual(try document(hybrid)["version"] as? Int, 3)
        XCTAssertEqual(try store.rules(in: hybrid).map(\.id), [exact.id, simulation.id])
        let ordered = [patterns[0], exact, patterns[1], simulation, patterns[2]]
        let saved = try store.save(ordered, basedOn: hybrid)
        XCTAssertFalse(saved.index.usesKey)
        XCTAssertEqual(try document(saved)["version"] as? Int, 4)

        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let snapshot = try reopened.recover()
        let restored = try reopened.rules(in: snapshot)
        XCTAssertEqual(restored.map(\.id), ordered.map(\.id))
        XCTAssertEqual(restored.map(\.scope), ordered.map(\.scope))
        XCTAssertEqual(restored.map(\.localhostPort), ordered.map(\.localhostPort))
        XCTAssertEqual(restored.map(\.executablePath), ordered.map(\.executablePath))
        XCTAssertTrue(restored.allSatisfy { !$0.enabled })
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(restored.map(\.match)), try encoder.encode(ordered.map(\.match)))
        XCTAssertEqual(try encoder.encode(restored.map(\.action)), try encoder.encode(ordered.map(\.action)))

        let downgraded = try reopened.save([exact, simulation], basedOn: snapshot)
        XCTAssertEqual(try document(downgraded)["version"] as? Int, 3)
        let exactOnly = try reopened.save([exact], basedOn: downgraded)
        XCTAssertEqual(try document(exactOnly)["version"] as? Int, 2)

        // Older versions cannot be used to smuggle pattern maps into an old-format rule list.
        var edited = try document(saved)
        for version in [2, 3] {
            edited["version"] = version
            try JSONSerialization.data(withJSONObject: edited).write(to: metadata(in: support))
            XCTAssertThrowsError(try reopened.bodies.load()) {
                XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
            }
        }
    }

    func testLimitedSimulationsRequireVersionFiveEvenWithPatternMaps() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let destination = try XCTUnwrap(MapRemoteOrigin("https://localhost:41005"))
        let pattern = SavedRule(anyAppMatch: .pattern(host: "*.example.test", path: "/*"),
                                action: .mapRemote(origin: destination))
        let unlimited = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .simulation(.init(mode: .drop)))
        let settings = NetworkSimulation(mode: .timeout, timeoutMs: 750, attemptLimit: 1000)
        var limited = SavedRule(executablePath: "/usr/bin/curl", match: .exact(method: "GET", url: url),
                                action: .simulation(settings))
        limited.enabled = true

        func document(_ snapshot: SavedMockBodyStore.Snapshot) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(snapshot.data)) as? [String: Any])
        }
        let single = try store.save([limited], basedOn: store.bodies.load())
        XCTAssertEqual(try document(single)["version"] as? Int, 5)
        let mixedRules = [pattern, unlimited, limited]
        let mixed = try store.save(mixedRules, basedOn: single)
        XCTAssertEqual(try document(mixed)["version"] as? Int, 5)
        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let restored = try reopened.recover()
        let rules = try reopened.rules(in: restored)
        XCTAssertEqual(rules.map(\.id), mixedRules.map(\.id))
        XCTAssertTrue(rules.allSatisfy { !$0.enabled })
        XCTAssertEqual(rules[1].action.simulation, unlimited.action.simulation)
        XCTAssertEqual(rules[2].action.simulation, settings)
        XCTAssertEqual(rules[2].executablePath, limited.executablePath)
        let v4 = try reopened.save([pattern, unlimited], basedOn: restored)
        XCTAssertEqual(try document(v4)["version"] as? Int, 4)
        let v3 = try reopened.save([unlimited], basedOn: v4)
        XCTAssertEqual(try document(v3)["version"] as? Int, 3)

        var invalid = limited
        invalid.action = .simulation(.init(mode: .shape, latencyMs: 1, attemptLimit: 1))
        XCTAssertThrowsError(try reopened.save([invalid], basedOn: v3))
        var edited = try document(mixed)
        edited["version"] = 4
        try JSONSerialization.data(withJSONObject: edited).write(to: metadata(in: support))
        XCTAssertThrowsError(try reopened.bodies.load()) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
        }
    }

    @MainActor
    func testReleasedV2RulesKeepDevelopmentScopeAndBodyAcrossResave() async throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let initial = try store.bodies.load()
        let body = Data("cafe\u{0301}\n".utf8)
        let draft = try store.bodies.makeDraft(reserving: body.count, basedOn: initial.revision)
        defer { try? draft.cancel() }
        let reference = try XCTUnwrap(draft.stage { write in
            try write(body)
            return (.complete, .editable)
        })
        let bodyFile = String(decoding: try JSONEncoder().encode(reference), as: UTF8.self)
        let ids = [UUID(), UUID(), UUID()]
        let localURL = "http://localhost:31005/orders?escaped=%2f"
        // v0.1.1 encoded this scope as app plus an optional localhostPort, with no scope field.
        let released = """
        {"version":2,"usesKey":true,"rules":[
          {"id":"\(ids[0])","app":"\(parcel)","localhostPort":31005,
           "match":{"exact":{"method":"POST","url":"\(localURL)"}},
           "action":{"mock":{"reply":{"status":500,"headers":[],"bodyFile":\(bodyFile),"delayMs":2000}}},
           "cachedAddresses":["127.0.0.1:31005"]},
          {"id":"\(ids[1])","app":"\(parcel)",
           "match":{"exact":{"method":"POST","url":"\(url)"}},
           "action":{"breakpoint":{"phases":["request","response"]}},"cachedAddresses":[]},
          {"id":"\(ids[2])","app":"\(parcel)","localhostPort":31005,
           "match":{"exact":{"method":"POST","url":"\(localURL)"}},
           "action":{"mapRemote":{"origin":"https://localhost:41005"}},"cachedAddresses":[]}
        ]}
        """
        _ = try store.bodies.commit(Data(released.utf8), basedOn: initial.revision, installing: [draft])
        try draft.cancel()

        func check(_ storage: SavedRuleStore, _ snapshot: SavedMockBodyStore.Snapshot) throws {
            let rules = try storage.rules(in: snapshot)
            XCTAssertEqual(rules.map(\.id), ids)
            XCTAssertEqual(rules.map(\.app), [parcel, parcel, parcel])
            XCTAssertEqual(rules.map(\.localhostPort), [31005, nil, 31005])
            XCTAssertTrue(rules.allSatisfy { $0.scope == nil && $0.executablePath == nil && !$0.enabled })
            guard rules.count == 3,
                  case .mock(let reply) = rules[0].action,
                  case .breakpoint(let phases) = rules[1].action,
                  case .mapRemote(let origin, nil) = rules[2].action else {
                XCTFail("Expected the released mock, breakpoint and map")
                return
            }
            XCTAssertEqual(rules[0].cachedAddresses, ["127.0.0.1:31005"])
            XCTAssertTrue(rules[0].match.matchesExactly(method: "POST", url: localURL))
            XCTAssertTrue(rules[1].match.matchesExactly(method: "POST", url: url))
            XCTAssertTrue(rules[2].match.matchesExactly(method: "POST", url: localURL))
            XCTAssertEqual(reply.status, 500)
            XCTAssertEqual(reply.bodyFile, reference)
            XCTAssertEqual(reply.delayMs, 2000)
            XCTAssertEqual(phases, [.request, .response])
            XCTAssertEqual(origin.url, "https://localhost:41005")
            var fetched = Data()
            try storage.bodies.read(reference) { fetched.append($0) }
            XCTAssertEqual(fetched, body)
        }

        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let snapshot = try reopened.recover()
        try check(reopened, snapshot)

        let grant = LiveCaptureTestCase.parcel
        var policy = LiveCaptureTestCase.developmentPolicy()
        CaptureSession.PolicyIntent.grantLocalhost(grant, 31005, https: true).apply(to: &policy)
        let capture = CaptureSession(savedRuleStore: reopened)
        XCTAssertEqual(capture.savedRules.map(\.id), ids)
        let socket = try EventSocket()
        let session = capture.startForTesting(.allApps(policy: policy), socket: socket)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path, receiveTimeout: 4)
        engine.send(WireLine.ready(session, #","scopedLocalhost":true"#))
        guard await eventually("capture to go live", until: { capture.phase == .live }) else { return }

        func confirmPublication(_ indices: [Int], revision: Int = 1) async throws {
            let incoming = await engine.command()
            let command = try XCTUnwrap(incoming)
            XCTAssertEqual(command["type"] as? String, "setRules")
            XCTAssertEqual(command["policyRevision"] as? Int, revision)
            let rules = try XCTUnwrap(command["rules"] as? [[String: Any]])
            XCTAssertEqual(rules.compactMap { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) },
                           indices.map { ids[$0] })
            XCTAssertTrue(rules.allSatisfy { $0["app"] as? String == parcel && $0["scope"] == nil })
            let ports: [Int?] = [31005, nil, 31005]
            XCTAssertEqual(rules.map { $0["localhostPort"] as? Int }, indices.map { ports[$0] })
            engine.answer(command, session: session)
            await eventually("engine to confirm the enabled rules") { capture.activeRules.map(\.id) == indices.map { ids[$0] } }
        }

        // Publish the restored breakpoint and map without a mock-file transfer.
        for index in [1, 2] {
            var enabled = capture.savedRules[index]
            enabled.enabled = true
            try await capture.saveRule(enabled)
            try await confirmPublication(Array(1...index))
            XCTAssertEqual(capture.ruleBindings[enabled.id], grant)
        }
        let revoke = Task { await capture.applyPolicy(.revokeDevelopmentApp(grant.app)) }
        let incoming = await engine.command()
        engine.answer(try XCTUnwrap(incoming), session: session)
        let result = await revoke.value
        XCTAssertEqual(result, .installed(revision: 2))
        try await confirmPublication([2], revision: 2)
        XCTAssertEqual(capture.savedRules.map(\.enabled), [false, false, true])
        XCTAssertNil(capture.ruleBindings[ids[1]])
        XCTAssertEqual(capture.ruleBindings[ids[2]], grant)

        let relaunched = try SavedRuleStore(supportDirectory: support, keys: keys)
        try check(relaunched, relaunched.recover())
    }

    func testMapRemoteEscapedPathValidation() throws {
        for valid in ["/", "/a//b/", "/dev/a%2Fb/%3f/%23/%25/%C3%A9/", "/AZaz09._~!$&'()*+,;=:@/-",
                      "/" + String(repeating: "a", count: 4095)] {
            XCTAssertEqual(MapRemotePath(valid)?.escaped, valid)
        }
        for invalid in ["", "relative", "//host/a", "https://host/a", "/p?", "/p#", "/a\\b", "/a b", "/a\t",
                        "/a\n", "/a\0", "/\u{7F}", "/café", "/a[1]", "/p%", "/p%2", "/p%GG",
                        "/" + String(repeating: "a", count: 4096)] {
            XCTAssertNil(MapRemotePath(invalid), invalid)
            let encoded = try JSONSerialization.data(withJSONObject: ["mapRemote": ["origin": "https://localhost",
                                                                                     "destinationPath": invalid]])
            XCTAssertThrowsError(try JSONDecoder().decode(SavedRule.Action.self, from: encoded), invalid)
        }
    }

    func testMockCacheAndDisabledRelaunch() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        var mock = SavedRule(app: parcel, match: .exact(method: "POST", url: url),
                             action: .mock(reply: .init(status: 204, headers: [], body: "")))
        for index in 1...9 {
            mock.rememberDestination("192.0.2.\(index):443")
        }
        XCTAssertEqual(mock.cachedAddresses, (2...9).reversed().map { "192.0.2.\($0):443" })
        mock.rememberDestination("192.0.2.2:443")
        mock.rememberDestination("[2001:db8::1]:8443")
        mock.rememberDestination("192.0.2.2:8443")
        let expected = ["192.0.2.2:8443", "[2001:db8::1]:8443", "192.0.2.2:443"]
            + (5...9).reversed().map { "192.0.2.\($0):443" }
        XCTAssertEqual(mock.cachedAddresses, expected)

        mock.match = .pattern(scheme: .https, host: "api.example.test", path: "/v1/*")
        mock.enabled = false
        try store.save([mock], basedOn: store.bodies.load())
        XCTAssertEqual(try store.rules(in: store.bodies.load()).first?.cachedAddresses, expected)

        mock.enabled = true
        var stop = breakpoint(app: parcel)
        stop.enabled = true
        stop.rememberDestination("192.0.2.1:443")
        try store.save([mock, stop], basedOn: store.bodies.load())
        let data = try Data(contentsOf: metadata(in: support))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let records = try XCTUnwrap(json["rules"] as? [[String: Any]])
        XCTAssertTrue(records.allSatisfy { $0["enabled"] == nil })
        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let loaded = try reopened.rules(in: reopened.bodies.load())
        XCTAssertEqual(loaded.map(\.enabled), [false, false])
        XCTAssertEqual(loaded.map(\.cachedAddresses), [expected, []])

        var injected = records
        injected[0]["enabled"] = true
        var edited = json
        edited["rules"] = injected
        try JSONSerialization.data(withJSONObject: edited).write(to: metadata(in: support))
        XCTAssertEqual(try store.rules(in: store.bodies.load()).map(\.enabled), [false, false])
    }

    func testReadOnlyBinarySurvivesRelaunchAndMetadataOnlySave() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let basis = try store.bodies.load()
        let data = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 * 31) })
        let draft = try store.bodies.makeDraft(reserving: data.count, basedOn: basis.revision)
        let reference = try XCTUnwrap(draft.stage { write in
            try write(data)
            return (.complete, .readOnly)
        })
        var mock = SavedRule(app: parcel, match: .exact(method: "POST", url: url),
                             action: .mock(reply: .init(status: 200, headers: [Header("Content-Type", "image/png")],
                                                       body: nil, bodyFile: reference)))
        mock.enabled = true
        try store.save([mock], basedOn: basis, installing: [draft])
        try draft.cancel()

        let reopened = try SavedRuleStore(supportDirectory: support, keys: keys)
        let snapshot = try reopened.recover()
        let loaded = try XCTUnwrap(reopened.rules(in: snapshot).first)
        XCTAssertFalse(loaded.enabled)
        XCTAssertEqual(loaded.action.mockReply?.bodyFile, reference)
        var editor = try SavedMockDraft(rule: loaded, appTitle: "Parcel")
        XCTAssertTrue(editor.isReadOnly)
        editor.status = "422"
        editor.headers = "Content-Type: image/png\nX-Test: ok"
        let edited = try editor.savedRule()
        try reopened.save([edited], basedOn: snapshot)
        XCTAssertEqual(edited.action.mockReply?.bodyFile, reference)
        var restored = Data()
        try reopened.bodies.read(reference) { restored.append($0) }
        XCTAssertEqual(restored, data)
        editor.headers = "Content-Type: text/plain"
        XCTAssertThrowsError(try editor.savedRule())
        editor.target.method = "HEAD"
        XCTAssertThrowsError(try editor.savedRule())
    }

    func testCompleteDecodedMocksHonorBothCutoffsAndRequireTheTrailer() throws {
        let support = try supportDirectory()
        let storage = try SavedRuleStore(supportDirectory: support, keys: keys)
        let sourceRoot = support.deletingLastPathComponent().appending(path: "CaptureSpool")
        let spool = try BodySpool(root: sourceRoot, id: UUID().uuidString)
        defer { spool.discard() }
        let snapshot = try storage.bodies.load()

        func stage(_ wire: Data, mime: String, encoding: String = "gzip") throws
            -> (SavedMockBodyStore.Reference?, String) {
            let id = UUID().uuidString.lowercased()
            let request = BodyRequest(flowID: id, side: .response,
                stored: StoredBody(bytes: wire.count, complete: true, encoding: encoding), contentType: mime)
            try spool.write(request.name, contents: wire)
            let reader = try spool.open(request.name)
            let draft = try storage.bodies.makeDraft(reserving: SavedMockBodyStore.bodyLimit, basedOn: snapshot.revision)
            defer { try? draft.cancel() }
            return try ResponseMock.stage(reader, request: request, headers: [Header("Content-Type", mime)], draft: draft)
        }

        let exact = try CodingCorpus.data("mock-text-at-limit")
        let (editable, text) = try stage(exact, mime: "text/plain; charset=utf-8")
        XCTAssertEqual(editable?.bytes, 4 << 20)
        XCTAssertEqual(editable?.mode, .editable)
        XCTAssertEqual(text.utf8.count, 4 << 20)
        let (readOnly, noText) = try stage(CodingCorpus.data("mock-text-over-limit"), mime: "text/plain")
        XCTAssertEqual(readOnly?.bytes, (4 << 20) + 1)
        XCTAssertEqual(readOnly?.mode, .readOnly)
        XCTAssertTrue(noText.isEmpty)
        XCTAssertEqual(try stage(CodingCorpus.data("bomb-gzip"), mime: "application/octet-stream").0?.bytes, 16 << 20)
        XCTAssertThrowsError(try stage(CodingCorpus.data("mock-binary-over-limit"), mime: "application/octet-stream")) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .unfinished(.capped))
        }
        XCTAssertThrowsError(try stage(exact.dropLast(), mime: "text/plain")) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .unfinished(.truncated))
        }
        var corrupt = exact
        corrupt[corrupt.count - 8] ^= 1
        XCTAssertThrowsError(try stage(corrupt, mime: "text/plain"))
        XCTAssertThrowsError(try stage(exact, mime: "text/plain", encoding: "unknown"))
    }

    func testReplacementLeavesOpenReaderOnOldSnapshotAndFilesPrivate() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let old = breakpoint(app: parcel)
        let new = breakpoint(app: parcel)
        try store.save([old], basedOn: store.bodies.load())
        let before = try Data(contentsOf: metadata(in: support))
        let reader = try FileHandle(forReadingFrom: metadata(in: support))
        defer { try? reader.close() }

        XCTAssertThrowsError(try store.save([new, new], basedOn: store.bodies.load())) {
            XCTAssertEqual($0 as? SavedRuleStore.StoreError, .duplicateID)
        }
        XCTAssertEqual(try Data(contentsOf: metadata(in: support)), before)

        try store.save([new], basedOn: store.bodies.load())
        XCTAssertEqual(try reader.readToEnd(), before)
        XCTAssertEqual(try store.rules(in: store.bodies.load()).map(\.id), [new.id])
        let attributes = try FileManager.default.attributesOfItem(atPath: metadata(in: support).path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        let filenames = try FileManager.default.contentsOfDirectory(atPath: metadata(in: support).deletingLastPathComponent().path)
        XCTAssertFalse(filenames.contains { $0.hasPrefix(".snapshot-") })
    }

    func testFailedReplacementCleansTemporaryFile() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        try FileManager.default.createDirectory(at: metadata(in: support), withIntermediateDirectories: true)
        let existing = metadata(in: support).appending(path: "existing")
        try Data([1]).write(to: existing)

        XCTAssertThrowsError(try store.save([breakpoint(app: parcel)], basedOn: store.bodies.load()))
        XCTAssertEqual(try Data(contentsOf: existing), Data([1]))
        let filenames = try FileManager.default.contentsOfDirectory(atPath: metadata(in: support).deletingLastPathComponent().path)
        XCTAssertFalse(filenames.contains { $0.hasPrefix(".snapshot-") })
    }

    func testUnsupportedOrCorruptDocumentIsNotAnEmptyStore() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        try store.save([], basedOn: store.bodies.load())
        try Data(#"{"version":3,"usesKey":false,"rules":[]}"#.utf8).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.rules(in: store.bodies.load()))
        try Data(#"{"version":4,"usesKey":false,"rules":[]}"#.utf8).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.rules(in: store.bodies.load()))
        try Data("{".utf8).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.rules(in: store.bodies.load()))
    }

    func testVersionTwoDocumentRejectsSimulationRules() throws {
        let support = try supportDirectory()
        let store = try SavedRuleStore(supportDirectory: support, keys: keys)
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: url), action: .simulation(.init(mode: .offline)))
        let saved = try store.save([rule], basedOn: store.bodies.load())
        var document = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(saved.data)) as? [String: Any])
        XCTAssertEqual(document["version"] as? Int, 3)
        document["version"] = 2
        try JSONSerialization.data(withJSONObject: document).write(to: metadata(in: support))
        XCTAssertThrowsError(try store.bodies.load()) {
            XCTAssertEqual($0 as? SavedMockBodyStore.Failure, .invalidSnapshot)
        }
    }

    func testSharedExactRuleURLVectors() throws {
        let shared = try vectors("exact-rule-urls.json")
        let joiners = try XCTUnwrap(shared["joiners"] as? [String: Any])
        for group in [shared, joiners] {
            for (key, expected) in [("accepted", true), ("rejected", false)] {
                for url in try XCTUnwrap(group[key] as? [String]) {
                    XCTAssertEqual(SavedRule.Match.validExactURL(url), expected, url.debugDescription)
                }
            }
        }
    }

    func testMockEditorRefusesExactURLsTheEngineRejectsButLoadingKeepsThem() throws {
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let rule = SavedRule(anyAppMatch: .exact(method: "GET", url: "http://api.example.test:/orders"),
                             action: .mock(reply: .init(status: 200, headers: [], body: "")))
        // A file saved before the editor checked its URL still loads, so the rule can be edited or removed.
        try store.save([rule], basedOn: store.bodies.load())
        let loaded = try XCTUnwrap(store.rules(in: store.bodies.load()).first)
        var editor = try SavedMockDraft(rule: loaded, appTitle: "Any App")
        XCTAssertThrowsError(try editor.savedRule())
        for refused in ["http://api.example.test:0/orders", "http://api.example.test:99999/orders",
                        "http://api.example.test/a b"] {
            editor.target.url = refused
            XCTAssertThrowsError(try editor.savedRule(), refused)
        }
        editor.target.url = "http://api.example.test:8080/orders"
        XCTAssertNoThrow(try editor.savedRule())
    }

    func testSharedPatternRuleVectors() throws {
        let shared = try vectors("pattern-rules.json")
        let rule = SavedRule(app: parcel, match: .pattern(host: "api.example.test", path: "/"),
                             action: .mock(reply: .init(status: 200, headers: [], body: "")))
        func saved(_ change: (inout RuleMatchDraft) -> Void) throws -> SavedRule.Match? {
            var editor = try SavedMockDraft(rule: rule, appTitle: "Parcel")
            change(&editor.target)
            return try? editor.savedRule().match
        }
        for (field, key) in [(\RuleMatchDraft.path, "paths"), (\RuleMatchDraft.method, "methods")] {
            let group = try XCTUnwrap(shared[key] as? [String: [String]])
            for value in try XCTUnwrap(group["accepted"]) {
                XCTAssertNotNil(try saved { $0[keyPath: field] = value }, value.debugDescription)
            }
            for value in try XCTUnwrap(group["rejected"]) {
                XCTAssertNil(try saved { $0[keyPath: field] = value }, value.debugDescription)
            }
        }
        let ports = try XCTUnwrap(shared["ports"] as? [String: [Int]])
        for port in try XCTUnwrap(ports["accepted"]) { XCTAssertNotNil(try saved { $0.port = String(port) }, "\(port)") }
        for port in try XCTUnwrap(ports["rejected"]) { XCTAssertNil(try saved { $0.port = String(port) }, "\(port)") }
        for case let vector as [String: Any] in try XCTUnwrap(shared["hosts"] as? [Any]) {
            let host = try XCTUnwrap(vector["host"] as? String)
            var savedHost: String?
            if case .pattern(_, _, let key, _, _) = try saved({ $0.host = host }) { savedHost = key }
            XCTAssertEqual(savedHost, vector["key"] as? String, host.debugDescription)
        }
    }

    func testMockEditorRefusesPatternPathsTheEngineRejectsButLoadingKeepsThem() throws {
        let store = try SavedRuleStore(supportDirectory: supportDirectory(), keys: keys)
        let rule = SavedRule(app: parcel, match: .pattern(host: "api.example.test", path: "/a b"),
                             action: .mock(reply: .init(status: 200, headers: [], body: "")))
        // A file saved before the editor checked the path still loads, so the rule can be edited or removed.
        try store.save([rule], basedOn: store.bodies.load())
        let loaded = try XCTUnwrap(store.rules(in: store.bodies.load()).first)
        var editor = try SavedMockDraft(rule: loaded, appTitle: "Parcel")
        XCTAssertTrue(editor.target.isPattern)
        XCTAssertThrowsError(try editor.savedRule())
        editor.target.path = "/a%20b"
        XCTAssertNoThrow(try editor.savedRule())
    }
}
