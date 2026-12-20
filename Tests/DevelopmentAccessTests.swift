import Darwin
import Foundation
import SystemExtensions
import XCTest
@testable import Mitten

@MainActor
final class DevelopmentAccessTests: LiveCaptureTestCase {
    // MARK: setPolicy and the heartbeat, over the event socket

    private func signedGuideApp(root: String, digit: Character) throws -> DevelopmentAppGrant {
        let evidence = PolicyGrant(app: Self.parcel.app, roots: [root], binding: Self.parcel.binding,
            developmentCode: .init(path: root + "/Contents/MacOS/Parcel", cdHash: String(repeating: digit, count: 40)))
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(evidence))
        return try JSONDecoder().decode(DevelopmentAppGrant.self, from: JSONSerialization.data(withJSONObject: [
            "title": "Parcel", "evidence": json
        ]))
    }

    func testGuidedAppRequiresObservedMainExecutableAndCurrentProcessGeneration() throws {
        let selected = try signedGuideApp(root: "/Applications/Parcel.app", digit: "a")
        let other = try signedGuideApp(root: "/Applications/Parcel Other.app", digit: "b")
        let path = try XCTUnwrap(selected.evidence.developmentCode?.path)
        let scope = TrafficScope(kind: .app, key: selected.id, title: selected.title)
        let defaults = scratchDefaults()
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.approveHTTPS(other)
        try saved.save(to: defaults)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        XCTAssertEqual(capture.appGrant(for: scope), other)
        XCTAssertNil(capture.appGrant(for: scope, matching: selected.evidence))

        let origin = FlowEvent.Origin(pid: 17, pidVersion: 9, path: path)
        let label = TargetLabel(name: "Parcel", pid: 17, appIdentity: selected.id, path: path)
        let candidate = GuidedHTTPSCandidate(session: "run", flowID: "picked", target: .app(label, origin))
        let hash = try XCTUnwrap(selected.evidence.developmentCode?.cdHash)
        XCTAssertTrue(candidate.verifiesApp(selected, runningHash: { $0 == origin ? hash : nil }))
        XCTAssertFalse(candidate.verifiesApp(other, runningHash: { _ in hash }))
        XCTAssertFalse(candidate.verifiesApp(selected, runningHash: { _ in nil }), "Running code evidence is unavailable")
        XCTAssertFalse(candidate.verifiesApp(selected, runningHash: { _ in other.evidence.developmentCode?.cdHash }))
        var helper = origin
        helper.path = "/Applications/Parcel.app/Contents/Helpers/ParcelAux"
        let helperCandidate = GuidedHTTPSCandidate(session: "run", flowID: "helper", target: .app(label, helper))
        XCTAssertFalse(helperCandidate.verifiesApp(selected, runningHash: { _ in hash }))
    }

    func testGuidedGrantsRollBackWhenFinderArrivesDuringPolicyAcknowledgement() async throws {
        let oldApp = try signedGuideApp(root: "/Applications/Old Parcel.app", digit: "a")
        let newApp = try signedGuideApp(root: "/Applications/New Parcel.app", digit: "b")
        let oldService = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                                 leafSHA256: String(repeating: "a", count: 64))
        let newService = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.2:8443",
                                                 leafSHA256: String(repeating: "b", count: 64))
        for grant: GuidedHTTPSGrant in [.app(newApp), .service(newService)] {
            let defaults = scratchDefaults()
            var saved = DevelopmentHTTPSGrants(defaults: defaults)
            saved.approveHTTPS(oldApp)
            saved.services = [oldService]
            saved.localhost = [.init(client: oldApp, port: 31005)]
            try saved.save(to: defaults)
            let initial = saved.policy(available: { _ in true })
            let (capture, engine, id, socket) = try await liveAllApps(policy: initial,
                ruleStore: nil, defaults: defaults, scopedLocalhost: true)
            defer { capture.stop(); _ = socket }
            let launch = MittenLaunch()
            launch.windowAppeared(capture)
            let consent = Task {
                try await capture.commitHTTPSGrantForTesting(grant) {
                    launch.document == nil && capture.liveGuideSession == id
                }
            }
            let enable = await engine.command()
            launch.receive(URL(fileURLWithPath: "/tmp/Parcel.mitten"))
            engine.answer(try XCTUnwrap(enable), session: id)
            let rollback = await engine.command()
            engine.answer(try XCTUnwrap(rollback), session: id)
            do { try await consent.value; XCTFail("Persisted consent after Finder queued a replacement") }
            catch { XCTAssertTrue(error.localizedDescription.contains("reviewed target changed")) }
            XCTAssertEqual(capture.currentPolicy?.mockGrant(for: oldApp.id, localhostPort: nil), oldApp.evidence)
            XCTAssertEqual(capture.currentPolicy?.localhostPorts?[oldApp.id], 31005)
            XCTAssertEqual(capture.currentPolicy?.httpsServices, [oldService])
            XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).apps, [oldApp])
            XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).services, [oldService])
            XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).localhost?.first?.port, 31005)
        }
    }

    func testGuidedConsentAndProgressDoNotCarryIntoPolicyRecovery() async throws {
        let defaults = scratchDefaults()
        let savedService = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                                   leafSHA256: String(repeating: "a", count: 64))
        let proposal = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.2:8443",
                                                leafSHA256: String(repeating: "b", count: 64))
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.services = [savedService]
        try saved.save(to: defaults)
        let (capture, engine, id, socket) = try await liveAllApps(policy: saved.policy(), ruleStore: nil, defaults: defaults)
        defer { capture.stop(); _ = socket }
        XCTAssertTrue(capture.watchGuidedHTTPS(.service(savedService), in: id))
        let newSocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (newSocket, nil) }
        let consent = Task {
            try await capture.commitHTTPSGrantForTesting(.service(proposal)) { capture.liveGuideSession == id }
        }
        let pending = await engine.command()
        XCTAssertEqual(pending?["type"] as? String, "setPolicy")
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually(timeout: .seconds(2)) { recoveryID != nil }
        XCTAssertNil(capture.guidedHTTPS)
        XCTAssertEqual(capture.allAppsStarts.first.flatMap { $0 }?.httpsServices, [savedService])
        let replacementID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: newSocket.path, receiveTimeout: 12)
        replacement.send(WireLine.ready(replacementID))
        do { try await consent.value; XCTFail("Carried unconfirmed consent into recovery") }
        catch { XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).services, [savedService]) }
    }

    func testStaleGuidedApprovalRestoresLocalhostAfterTrustSuspension() async throws {
        let defaults = scratchDefaults()
        let old = try signedGuideApp(root: "/Applications/Parcel Existing.app", digit: "a")
        let replacement = try signedGuideApp(root: "/Applications/Parcel Replacement.app", digit: "b")
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.approveHTTPS(old)
        saved.localhost = [.init(client: old, port: 31005)]
        try saved.save(to: defaults)
        let initial = saved.policy(available: { _ in true })
        let (capture, engine, id, socket) = try await liveAllApps(policy: initial, ruleStore: nil,
            defaults: defaults, scopedLocalhost: true)
        defer { capture.stop(); _ = socket }
        let launch = MittenLaunch()
        launch.windowAppeared(capture)
        let approval = Task {
            try await capture.commitHTTPSGrantForTesting(.app(replacement)) {
                launch.document == nil && capture.liveGuideSession == id
            }
        }
        let enabling = await engine.command()
        let suspension = Task { await capture.confirmDevelopmentTrustForTesting(false) }
        await eventually(timeout: .seconds(2)) { capture.queuedPolicyRequestsForTesting == 1 }
        launch.receive(URL(fileURLWithPath: "/tmp/Parcel.mitten"))
        engine.answer(try XCTUnwrap(enabling), session: id)
        let suspending = await engine.command()
        engine.answer(try XCTUnwrap(suspending), session: id)
        await suspension.value
        let rollback = await engine.command()
        engine.answer(try XCTUnwrap(rollback), session: id)
        do { try await approval.value; XCTFail("Saved the stale approval") }
        catch { XCTAssertTrue(error.localizedDescription.contains("reviewed target changed")) }
        XCTAssertFalse(capture.developmentCATrusted)
        XCTAssertNil(capture.currentPolicy?.mockGrant(for: old.id, localhostPort: nil))
        XCTAssertEqual(capture.currentPolicy?.mockGrant(for: old.id, localhostPort: 31005), old.evidence)
        XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).apps, [old])
        XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).localhost, saved.localhost)
    }

    func testGuidedPickerCompletionAndEnableObserveOnlyFreshRequestsFromChosenApp() async throws {
        let defaults = scratchDefaults()
        let oldCopy = try signedGuideApp(root: "/Applications/Parcel Old Copy.app", digit: "a")
        let chosen = try signedGuideApp(root: "/Applications/Parcel Chosen.app", digit: "b")
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.approveHTTPS(oldCopy)
        try saved.save(to: defaults)
        let (capture, engine, id, socket) = try await liveAllApps(policy: saved.policy(available: { _ in true }),
            ruleStore: nil, defaults: defaults)
        defer { capture.stop(); _ = socket }
        let admission = CertificateSetup.GuideAdmission(capture: capture, session: id,
            isCurrent: { capture.liveGuideSession == id }, hasQueuedReplacement: { false })
        let url = URL(filePath: "/Applications/Parcel Chosen.app")
        let selection = try await CertificateAppPicker.select(url, guide: admission, trusted: { true }) { _ in chosen }
        XCTAssertEqual(selection, chosen)
        XCTAssertNil(capture.guidedHTTPS, "The other copy's grant cannot start verification for the selected app")
        let approval = Task {
            try await CertificateAppPicker.enable(selection, guide: admission) { grant, condition in
                try await capture.commitHTTPSGrantForTesting(.app(grant), whileAdmitted: try XCTUnwrap(condition))
            }
        }
        let enabling = await engine.command()
        engine.answer(try XCTUnwrap(enabling), session: id)
        try await approval.value

        func event(_ row: String, from grant: DevelopmentAppGrant) -> FlowEvent {
            FlowEvent(sessionID: id, type: .request, flowID: row, method: "GET", url: "https://parcel.test/orders",
                      started: Date().timeIntervalSince1970 + 1,
                      developmentMockBinding: grant.evidence.developmentCode?.cdHash,
                      origin: .init(pid: 123, path: grant.evidence.developmentCode?.path))
        }
        func confirmFreshRequest(_ row: String) {
            XCTAssertEqual(capture.guidedHTTPS?.grant, .app(chosen))
            XCTAssertNil(capture.guidedHTTPS?.observedID)
            capture.receiveForTesting([event("other-copy", from: oldCopy)])
            XCTAssertNil(capture.guidedHTTPS?.observedID)
            capture.receiveForTesting([event(row, from: chosen)])
            XCTAssertEqual(capture.guidedHTTPS?.observedID, row)
        }
        confirmFreshRequest("new-approval")
        let reopened = try await CertificateAppPicker.select(url, guide: admission, trusted: { true }) { _ in chosen }
        XCTAssertEqual(reopened, selection)
        confirmFreshRequest("already-active")
    }

    func testGuidedProgressInvalidatesImmediatelyOnTrustLossAndRevocation() async throws {
        for revoke in [false, true] {
            let defaults = scratchDefaults()
            let service = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                                  leafSHA256: String(repeating: "a", count: 64))
            var settings = DevelopmentHTTPSGrants(defaults: defaults)
            settings.services = [service]
            try settings.save(to: defaults)
            let (capture, engine, id, socket) = try await liveAllApps(policy: settings.policy(), ruleStore: nil,
                                                                     defaults: defaults)
            defer { capture.stop(); _ = socket }
            XCTAssertTrue(capture.watchGuidedHTTPS(.service(service), in: id))
            let ca = CaptureCertificate(der: Data([1]), publicURL: URL(filePath: "/unused"))
            capture.run?.certificate = ca
            let removing = Task {
                if revoke { try await capture.revokeDevelopmentService(service) }
                else { await capture.accountCARemoved(ca) }
            }
            let pending = await engine.command()
            XCTAssertNil(capture.guidedHTTPS)
            XCTAssertFalse(capture.watchGuidedHTTPS(.service(service), in: id))
            engine.answer(try XCTUnwrap(pending), session: id)
            try await removing.value
            let persisted = DevelopmentHTTPSGrants(defaults: defaults).services ?? []
            XCTAssertEqual(persisted, revoke ? [] : [service])
        }
    }

    func testRemovingAccountCAStopsMatchingOrUnpreparedCaptureStartup() async {
        let ca = CaptureCertificate(der: Data([1]), publicURL: URL(filePath: "/unused"))
        let different = CaptureCertificate(der: Data([2]), publicURL: ca.publicURL)
        let modes: [CaptureSession.Run.Mode] = [.allApps, .proxyListener(port: 8090)]
        for mode in modes {
            for certificate in [nil, ca, different] {
                let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
                let current = capture.beginRun(mode: mode)
                defer { capture.stop() }
                current.certificate = certificate
                await capture.accountCARemoved(ca)
                XCTAssertEqual(current.ended, certificate?.der != different.der)
            }
        }
    }

    func testRemovingAccountCALeavesLocalProjectStartupInPlace() async throws {
        let ca = CaptureCertificate(der: Data([1]), publicURL: URL(filePath: "/unused"))
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let project = try LocalProjectRequest(name: "Parcel", http: "8080", https: "", upstreamCA: nil)
        let current = capture.beginRun(mode: .project(.init(project)))
        defer { capture.stop() }
        await capture.accountCARemoved(ca)
        XCTAssertFalse(current.ended)
    }

    func testObservedTrustLossStopsStartupWithThePreviouslyTrustedPolicy() async throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let socket = try EventSocket()
        _ = capture.startForTesting(.allApps(policy: Self.developmentPolicy()), socket: socket)
        defer { capture.stop() }
        XCTAssertEqual(capture.phase, .starting)
        await capture.confirmDevelopmentTrustForTesting(false)
        await eventually("the starting run to stop", timeout: .seconds(2)) { capture.phase == .idle }
    }

    func testDelayedPositiveTrustReadCannotUndoAccountCARemoval() async throws {
        var policy = CapturePolicyDocument.empty()
        policy.development = true
        let (capture, _, _, socket) = try await liveAllApps(policy: policy, ruleStore: nil, defaults: scratchDefaults())
        defer { capture.stop(); _ = socket }
        let ca = CaptureCertificate(der: Data([1]), publicURL: URL(filePath: "/unused"))
        capture.run?.certificate = ca
        var reply: CheckedContinuation<Bool, Never>?
        let earlier = Task {
            await capture.refreshDevelopmentTrust { _ in
                await withCheckedContinuation { reply = $0 }
            }
        }
        await eventually("the trust read to start", timeout: .seconds(2)) { reply != nil }
        let result = try XCTUnwrap(reply)

        await capture.accountCARemoved(ca)
        XCTAssertFalse(capture.developmentCATrusted)
        result.resume(returning: true)
        await earlier.value
        XCTAssertFalse(capture.developmentCATrusted)

        await capture.refreshDevelopmentTrust { _ in true }
        XCTAssertTrue(capture.developmentCATrusted)
    }

    func testRevokingWhileStartingStopsTheRunThatReadTheSavedGrant() async throws {
        let app = try signedGuideApp(root: "/Applications/Parcel.app", digit: "a")
        let service = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                              leafSHA256: String(repeating: "a", count: 64))
        let localhost = DevelopmentLocalhostGrant(client: app, port: 31005)
        let domain = "api.example.com"
        let revocations: [(String, (CaptureSession) async throws -> Void)] = [
            ("app", { try await $0.revokeDevelopmentHTTPS(app) }),
            ("service", { try await $0.revokeDevelopmentService(service) }),
            ("localhost", { try await $0.revokeLocalhost(localhost) }),
            ("inspection", { try await $0.setHTTPSInspection(.domain(domain), enabled: false) }),
        ]
        for (name, revoke) in revocations {
            let defaults = scratchDefaults()
            var saved = DevelopmentHTTPSGrants(defaults: defaults)
            saved.approveHTTPS(app)
            saved.services = [service]
            saved.localhost = [localhost]
            saved.inspection = HTTPSInspection(domains: [domain])
            try saved.save(to: defaults)
            let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
            let socket = try EventSocket()
            _ = capture.startForTesting(.allApps(policy: saved.policy(available: { _ in true })), socket: socket)
            defer { capture.stop() }
            XCTAssertEqual(capture.phase, .starting, name)
            try await revoke(capture)
            await eventually("\(name): the starting run to stop", timeout: .seconds(2)) { capture.phase == .idle }
        }
    }

    func testRevokingDuringPolicyRecoveryAppliesOnceTheReplacementIsReady() async throws {
        let defaults = scratchDefaults()
        let service = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                              leafSHA256: String(repeating: "a", count: 64))
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        saved.services = [service]
        try saved.save(to: defaults)
        let (capture, engine, _, socket) = try await liveAllApps(policy: saved.policy(), ruleStore: nil, defaults: defaults)
        defer { capture.stop(); _ = socket }
        let newSocket = try EventSocket()
        var recoveryID: String?
        capture.makePolicyRecoveryEngine = { recoveryID = $0; return (newSocket, nil) }
        let pause = Task { await capture.setPaused(true) }
        let pending = await engine.command()
        XCTAssertEqual(pending?["type"] as? String, "setPolicy")
        Darwin.shutdown(engine.fd, SHUT_RDWR)
        await eventually("the replacement run to start", timeout: .seconds(2)) { recoveryID != nil }
        let revoke = Task { try await capture.revokeDevelopmentService(service) }
        await eventually("the revocation to queue", timeout: .seconds(2)) { capture.queuedPolicyRequestsForTesting == 1 }
        XCTAssertEqual(capture.phase, .starting, "A recovery run does not read the saved grants, so it keeps starting")
        let replacementID = try XCTUnwrap(recoveryID)
        let replacement = try FakeEngine(path: newSocket.path, receiveTimeout: 12)
        replacement.send(WireLine.ready(replacementID))
        let update = await replacement.command()
        replacement.answer(try XCTUnwrap(update), session: replacementID)
        try await revoke.value
        _ = await pause.value
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(capture.currentPolicy?.paused, true)
        XCTAssertFalse(capture.currentPolicy?.httpsServices?.contains(service) ?? false)
    }

    func testDevelopmentGrantLeavesTheProviderOnItsOrdinaryRoutes() throws {
        var policy = Self.developmentPolicy()
        func verifyRouting(andEngineEligible eligible: Bool) throws {
            let routing = try XCTUnwrap(JSONSerialization.jsonObject(with: policy.routing()) as? [String: Any])
            XCTAssertEqual((routing["grants"] as? [[String: Any]])?.count, 0)
            XCTAssertEqual(routing["system"] as? Bool, policy.system)
            XCTAssertEqual(policy.httpsApps.contains(Self.parcel.app), eligible)
        }

        try verifyRouting(andEngineEligible: true)
        CaptureSession.PolicyIntent.showSystemProcesses(true).apply(to: &policy)
        policy.revision += 1
        try verifyRouting(andEngineEligible: true)
        CaptureSession.PolicyIntent.revokeDevelopmentApp(Self.parcel.app).apply(to: &policy)
        policy.revision += 1
        try verifyRouting(andEngineEligible: false)
        CaptureSession.PolicyIntent.grantDevelopmentApp(Self.parcel).apply(to: &policy)
        policy.revision = 1
        try verifyRouting(andEngineEligible: true)
    }

    func testHTTPSInspectionPersistsIndependentlyOfDevelopmentAccess() throws {
        let defaults = scratchDefaults()
        let apple = try HTTPSInspectionTarget.app(path: "/usr/bin/true", identity: "path:/usr/bin/true")
        let cli = PolicyGrant(app: "path:/opt/bin/ordinary-client", executable: "/opt/bin/ordinary-client", binding: "unsigned")
        var settings = DevelopmentHTTPSGrants(defaults: defaults)
        settings.inspection = HTTPSInspection()
        settings.inspection?.set(apple, enabled: true)
        settings.inspection?.set(.app(cli), enabled: true)
        settings.inspection?.set(.domain("api.example.com"), enabled: true)
        try settings.validate()
        try settings.save(to: defaults)
        var policy = DevelopmentHTTPSGrants(defaults: defaults).policy()
        CaptureSession.PolicyIntent.grantLocalhost(Self.parcel, 31005).apply(to: &policy)
        try policy.validate()
        XCTAssertNil(policy.mockGrant(for: cli.app, localhostPort: nil))
        XCTAssertEqual(policy.httpsDomains, ["api.example.com"])
        let routing = try XCTUnwrap(JSONSerialization.jsonObject(with: policy.routing()) as? [String: Any])
        XCTAssertEqual(routing["v"] as? Int, 3)
        XCTAssertEqual((routing["grants"] as? [[String: Any]])?.count, 2)
        XCTAssertEqual((routing["localhost"] as? [[String: Any]])?.count, 1)

        CaptureSession.PolicyIntent.setHTTPSInspection(.app(cli), false).apply(to: &policy)
        XCTAssertFalse(policy.inspectionApps?.contains(cli) ?? false)
        XCTAssertEqual(policy.httpsDomains, ["api.example.com"])
        CaptureSession.PolicyIntent.suspendDevelopmentHTTPS.apply(to: &policy)
        XCTAssertEqual(policy.localhostPorts?[Self.parcel.app], 31005)
        XCTAssertNil(policy.inspectionApps)
        XCTAssertTrue(policy.httpsDomains.isEmpty)
    }

    func testLegacyDebugHTTPSGrantsAreIgnored() throws {
        let defaults = scratchDefaults()
        let parcel = try signedGuideApp(root: "/Applications/Parcel.app", digit: "a")
        var legacy = DevelopmentHTTPSGrants(defaults: defaults)
        legacy.approveHTTPS(parcel)
        legacy.inspection = HTTPSInspection(domains: ["api.example.com"])
        defaults.set(try JSONEncoder().encode(legacy), forKey: "httpsEnablement.v1")

        let grants = DevelopmentHTTPSGrants(defaults: defaults)
        XCTAssertTrue(grants.apps.isEmpty)
        XCTAssertNil(grants.inspection)

        try legacy.save(to: defaults)
        XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).apps, [parcel])
        XCTAssertEqual(DevelopmentHTTPSGrants(defaults: defaults).inspection?.domains, ["api.example.com"])
    }

    func testDisablingAppInspectionKeepsTheSeparateDomainApproval() async throws {
        let defaults = scratchDefaults()
        let app = PolicyGrant(app: "path:/opt/bin/client", executable: "/opt/bin/client", binding: "unsigned")
        let domain = "api.example.com"
        var settings = DevelopmentHTTPSGrants(defaults: defaults)
        settings.inspection = HTTPSInspection(apps: [app], domains: [domain])
        try settings.save(to: defaults)
        let (capture, engine, id, socket) = try await liveAllApps(policy: settings.policy(), ruleStore: nil, defaults: defaults)
        defer { capture.stop(); _ = socket }

        let revoke = Task { try await capture.setHTTPSInspection(.app(app), enabled: false) }
        let command = await engine.command()
        let update = try XCTUnwrap(command)
        XCTAssertEqual(update["type"] as? String, "setPolicy")
        XCTAssertNil(update["inspectionApps"])
        XCTAssertEqual(update["httpsDomains"] as? [String], [domain])
        engine.answer(update, session: id)
        try await revoke.value

        XCTAssertFalse(capture.isHTTPSInspectionActive(.app(app)))
        XCTAssertTrue(capture.isHTTPSInspectionActive(.domain(domain)))
        let saved = try XCTUnwrap(DevelopmentHTTPSGrants(defaults: defaults).inspection)
        XCTAssertTrue(saved.apps.isEmpty)
        XCTAssertEqual(saved.domains, [domain])
    }

    func testChangingBuildInEitherScopeRetiresTheIncompatibleSavedGrant() throws {
        let defaults = scratchDefaults()
        let local = try signedGuideApp(root: "/Applications/Parcel Local.app", digit: "a")
        let remote = try signedGuideApp(root: "/Applications/Parcel Remote.app", digit: "b")
        let scope = DevelopmentLocalhostGrant(client: local, port: 31005)
        var saved = DevelopmentHTTPSGrants(defaults: defaults)
        // Both signed builds can remain available. Only the last explicitly approved build survives.
        saved.approveLocalhost(scope)
        saved.approveHTTPS(remote)
        try saved.save(to: defaults)
        let remoteStart = DevelopmentHTTPSGrants(defaults: defaults).policy(available: { _ in true })
        XCTAssertEqual(remoteStart.mockGrant(for: remote.id, localhostPort: nil), remote.evidence)
        XCTAssertNil(remoteStart.mockGrant(for: local.id, localhostPort: scope.port))

        saved.approveLocalhost(scope)
        try saved.save(to: defaults)
        let localStart = DevelopmentHTTPSGrants(defaults: defaults).policy(available: { _ in true })
        XCTAssertNil(localStart.mockGrant(for: remote.id, localhostPort: nil))
        XCTAssertEqual(localStart.mockGrant(for: local.id, localhostPort: scope.port), local.evidence)

        saved.approveHTTPS(local)
        try saved.save(to: defaults)
        let combined = DevelopmentHTTPSGrants(defaults: defaults).policy(available: { _ in true })
        XCTAssertEqual(combined.mockGrant(for: local.id, localhostPort: nil), local.evidence)
        XCTAssertEqual(combined.mockGrant(for: local.id, localhostPort: scope.port), local.evidence)
    }
}
