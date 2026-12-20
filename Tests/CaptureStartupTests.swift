import AppKit
import SwiftUI
import XCTest
@testable import Mitten

@MainActor
final class CaptureStartupTests: XCTestCase {
    private let fixture = URL(fileURLWithPath: "/tmp/Parcel.mitten")

    func testClientConfigurationDismissesOnListenerLossOrReplacement() async throws {
        for replacement in [nil, ProxyListenerConfiguration(port: 9191, access: .passwordFree)] {
            let capture = CaptureSession(savedRuleStore: nil)
            let listener = ProxyListenerConfiguration(port: 9191, access: .password(String(repeating: "b", count: 64)))
            capture.listener = listener
            var dismissed = false
            let host = NSHostingView(rootView: ListenerDetails(capture: capture, listener: listener) { dismissed = true })
            host.frame = NSRect(x: 0, y: 0, width: 422, height: 380)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 100)
            XCTAssertFalse(dismissed)
            capture.listener = replacement
            await eventually("Stale client configuration closes") {
                host.layoutSubtreeIfNeeded()
                return dismissed
            }
            XCTAssertEqual(host.fittingSize.height, 0)
        }
    }

    func testProxyListenerRequiresMatchingReadyAndRevokesCredentialOnStop() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: socket)
        defer { capture.stop() }
        let current = try XCTUnwrap(capture.run)
        let launch = try capture.proxyListenerLaunch(current, socket: socket, port: 9191)
        let path = try XCTUnwrap(launch.environment["MITTEN_LISTENER_CONFIG"])
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)
        capture.receiveForTesting([FlowEvent(sessionID: "other-run", type: .ready, mode: "proxyListener", listenerPort: 9191)])
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "localProject", listenerPort: 9191)])
        XCTAssertEqual(capture.phase, .starting)
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9192)])
        XCTAssertEqual(capture.phase, .starting)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9191)])
        XCTAssertEqual(capture.phase, .live)
        XCTAssertEqual(capture.listenerPort, 9191)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        guard case .password(let password) = capture.listener?.access else { return XCTFail("Expected credentials") }
        XCTAssertEqual(password.count, 64)
        XCTAssertFalse(capture.capturesApps)
        capture.stop()
        XCTAssertNil(capture.listenerPort)
        XCTAssertNil(capture.listener)
    }

    func testPasswordFreeStandaloneWritesExplicitConfigOnlyForThisRun() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(.proxyListener(port: 19234), socket: socket)
        defer { capture.stop() }
        let current = try XCTUnwrap(capture.run)
        current.listener = .init(port: 19234, access: .passwordFree)
        let launch = try capture.proxyListenerLaunch(current, socket: socket, port: 19234)
        XCTAssertEqual(launch.arguments, ["--mode", "regular@127.0.0.1:19234"])
        let path = try XCTUnwrap(launch.environment["MITTEN_LISTENER_CONFIG"])
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(config.keys), ["port", "authentication"])
        XCTAssertEqual(config["port"] as? Int, 19234)
        XCTAssertEqual(config["authentication"] as? String, "none")
        XCTAssertNil(capture.listener)
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 19234)])
        XCTAssertEqual(capture.listener?.access, .passwordFree)
        XCTAssertEqual(capture.listener?.proxyURL, "http://127.0.0.1:19234")
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        capture.stop()
        XCTAssertNil(capture.listener)
        XCTAssertNil(current.listener)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testCompanionPasswordFreeRequiresAcknowledgementAndResetsAfterStop() async throws {
        let suite = "MittenTests.Listener.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path)
        defer { engine.close() }
        engine.send(WireLine.ready(session))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }

        let enable = Task { await capture.setProxyListener(enabled: true, port: 19234, requirePassword: false) }
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        XCTAssertNil(capture.listener)
        XCTAssertEqual(command["authentication"] as? String, "none")
        XCTAssertNil(command["password"])
        engine.answer(command, session: session)
        let enabled = await enable.value
        XCTAssertTrue(enabled)
        XCTAssertEqual(capture.listener?.access, .passwordFree)
        XCTAssertEqual(capture.preferredListenerPort, 19234)
        let changed = await capture.setProxyListener(enabled: true, port: 19234)
        XCTAssertFalse(changed)
        for failure in ["busy", nil] {
            let stop = Task { await capture.setProxyListener(enabled: false) }
            let message = await engine.command()
            let disable = try XCTUnwrap(message)
            XCTAssertTrue(disable["port"] is NSNull)
            XCTAssertNil(disable["authentication"])
            engine.answer(disable, session: session, error: failure)
            let stopped = await stop.value
            XCTAssertEqual(stopped, failure == nil)
            XCTAssertEqual(capture.listener?.access, failure == nil ? nil : .passwordFree)
        }
        let restart = Task { await capture.setProxyListener(enabled: true, port: capture.preferredListenerPort) }
        let next = await engine.command()
        let protected = try XCTUnwrap(next)
        XCTAssertNil(protected["authentication"])
        XCTAssertEqual((protected["password"] as? String)?.count, 64)
        engine.answer(protected, session: session)
        let restarted = await restart.value
        XCTAssertTrue(restarted)
        XCTAssertEqual(capture.listener?.proxyURL, "http://127.0.0.1:19234")
        guard case .password = capture.listener?.access else { return XCTFail("Expected a protected listener") }
    }

    func testProxyListenerStartupConflictFailsBeforeReady() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: socket)
        defer { capture.stop() }
        let current = try XCTUnwrap(capture.run)
        let launch = try capture.proxyListenerLaunch(current, socket: socket, port: 9191)
        let path = try XCTUnwrap(launch.environment["MITTEN_LISTENER_CONFIG"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .diagnostic,
                                             reason: "addressInUse", category: "listenerUnavailable")])
        XCTAssertEqual(capture.issue?.message, "Port is already in use. Choose another proxy listener port.")
        XCTAssertNil(capture.listener)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    func testProxyListenerStopsIfItCannotRemoveItsStartupFile() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: socket)
        defer { capture.stop() }
        let scratch = try makeTemporaryDirectory()
        let current = try XCTUnwrap(capture.run)
        current.listenerConfigPath = scratch.path // unlink cannot remove a directory.

        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9191)])

        XCTAssertNotEqual(capture.phase, .live)
        XCTAssertNil(capture.listener)
        XCTAssertEqual(capture.issue?.message, "Mitten couldn’t remove the temporary proxy listener configuration.")
    }

    func testStandaloneRuleAndSourceBoundaries() throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let session = capture.startForTesting(.proxyListener(port: 9191), socket: try EventSocket())
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .ready, mode: "proxyListener", listenerPort: 9191)])
        let match = SavedRule.Match.exact(method: "GET", url: "https://api.example.test/")
        let action = SavedRule.Action.breakpoint(phases: [.request])
        XCTAssertTrue(capture.canEnableRule(SavedRule(anyAppMatch: match, action: action)))
        XCTAssertFalse(capture.canEnableRule(SavedRule(executablePath: "/usr/bin/curl", match: match, action: action)))
        XCTAssertFalse(capture.canEnableRule(SavedRule(app: "bundle:example", match: match, action: action)))
        capture.receiveForTesting([FlowEvent(sessionID: session, type: .request, flowID: "listener-flow",
                                             method: "GET", url: "https://api.example.test/", started: 1,
                                             source: "proxyListener")])
        XCTAssertEqual(capture.store.flows["listener-flow"]?.source, "proxyListener")
        XCTAssertNil(capture.store.flows["listener-flow"]?.origin)
        capture.stop()
    }

    func testCompanionListenerDiagnosticWinsOverAcknowledgementInOneBatch() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        let enabling = Task { await capture.setProxyListener(enabled: true) }
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        let answer = WireLine.answer(session, id: try XCTUnwrap(command["id"] as? String))
        let failure = WireLine.event("diagnostic", session,
                                     #","category":"listenerUnavailable","reason":"addressInUse""#)
        engine.send(contentsOf: [answer, failure])
        let enabled = await enabling.value
        XCTAssertFalse(enabled)
        XCTAssertNil(capture.listenerPort)
        XCTAssertNil(capture.listener)
        XCTAssertEqual(capture.listenerState, .failed)
    }

    func testCompanionListenerDiagnosticKeepsCommandLockedUntilAnswer() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let socket = try EventSocket()
        let session = capture.startForTesting(socket: socket)
        defer { capture.stop() }
        let engine = try FakeEngine(path: socket.path)
        engine.send(WireLine.ready(session))
        await eventually(timeout: .seconds(2)) { capture.phase == .live }
        let enabling = Task { await capture.setProxyListener(enabled: true) }
        let received = await engine.command()
        let command = try XCTUnwrap(received)
        engine.send(WireLine.event("diagnostic", session,
                                   #","category":"listenerUnavailable","reason":"addressInUse""#))
        await eventually(timeout: .seconds(2)) { capture.listenerState == .failed }
        XCTAssertTrue(capture.listenerCommandInFlight)
        let overlapping = await capture.setProxyListener(enabled: true, port: 9192)
        XCTAssertFalse(overlapping)
        engine.answer(command, session: session)
        let enabled = await enabling.value
        XCTAssertFalse(enabled)
        XCTAssertNil(capture.listenerPort)
        XCTAssertNil(capture.listener)
    }

    private func finishLaunching(_ launch: MittenLaunch) {
        launch.finishLaunching(openApplication: true)
    }

    private func shouldStart(_ startup: inout TrafficStartup, _ launch: MittenLaunch,
                             preview: Bool = false, off: Bool = false, ready: Bool = true) -> Bool {
        startup.shouldStart(launched: launch.finished && launch.ordinaryOpening, launchedForDocument: launch.launchedForDocument,
                            preview: preview, openingDocument: launch.windowOpenedForDocument,
                            captureOff: off, canStart: ready)
    }

    func testOrdinaryLaunchStartsOnceAndReopenWaitsForPreviousStop() {
        var startup = TrafficStartup()
        let launch = MittenLaunch()
        XCTAssertFalse(shouldStart(&startup, launch))
        finishLaunching(launch)
        XCTAssertTrue(shouldStart(&startup, launch))
        XCTAssertFalse(shouldStart(&startup, launch), "Manual Stop does not auto-start this window")

        startup.windowClosed()
        XCTAssertFalse(shouldStart(&startup, launch, ready: false))
        XCTAssertTrue(shouldStart(&startup, launch))
        XCTAssertFalse(shouldStart(&startup, launch))
    }

    func testHelpRequestYieldsToFinderAndKeepsCaptureOff() {
        let defaults = scratchDefaults()
        defaults.set(true, forKey: CaptureSession.captureOffKey)
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let launch = MittenLaunch()
        launch.requestLiveGuide()
        launch.windowAppeared(capture)
        XCTAssertTrue(launch.takeLiveGuideRequest())
        XCTAssertFalse(launch.takeLiveGuideRequest())
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertTrue(capture.captureOff)
        XCTAssertNil(defaults.object(forKey: CaptureSession.firstUseDecisionKey))
        launch.setWindowHasModal(true)
        launch.requestLiveGuide()
        launch.setWindowHasModal(false)
        XCTAssertFalse(launch.takeLiveGuideRequest())
        launch.requestLiveGuide()
        launch.receive(fixture)
        XCTAssertFalse(launch.takeLiveGuideRequest())
        XCTAssertEqual(launch.takeDocument()?.url, fixture)
    }

    func testLiveGuideApprovalRecoveryAndReadyProjections() {
        typealias Progress = LiveCaptureGuide.Progress
        func step(_ phase: CaptureSession.Phase, _ panel: CaptureSetupPanel.State? = nil,
                  _ issue: CaptureIssue.Action? = nil, first: Bool = false, skipped: Bool = false) -> Progress {
            Progress.current(phase: phase, panel: panel, issue: issue, firstTraffic: first,
                             paused: false, filtered: true, skippedHTTPS: skipped)
        }
        XCTAssertEqual(step(.starting, .extensionApproval), .setup)
        XCTAssertEqual(step(.starting, .proxyApproval), .setup)
        XCTAssertEqual(step(.idle, nil, .approval), .approvalRecovery)
        XCTAssertEqual(step(.idle, .failed(.proxyConfiguration), .retry), .recovery)
        XCTAssertEqual(step(.starting, .starting(.engine)), .setup)
        XCTAssertEqual(step(.idle, .off), .start)
        XCTAssertEqual(step(.live), .waiting(paused: false, filtered: true))
        XCTAssertEqual(step(.live, first: true, skipped: true), .traffic(skippedHTTPS: true, paused: false, filtered: true))
    }

    func testLiveGuideSeesReadyBatchWithoutResettingTrafficView() throws {
        let store = FlowStore(rowLimit: 2)
        let capture = CaptureSession(store: store, savedRuleStore: nil)
        try capture.openParcelSample(rememberFirstUse: false)
        let domain = TrafficScope(kind: .domain, key: "parcel.test", title: "parcel.test")
        store.setScope(domain)
        store.setFilter("my filter")
        let run = capture.startForTesting(.allApps(preserveTrafficView: true), socket: try EventSocket(), bodies: nil)
        defer { capture.stop() }
        let context = LiveGuideContext(capture)
        let early = FlowEvent(sessionID: run, type: .request, flowID: "early", url: "http://parcel.test/early", started: 1)
        let next = FlowEvent(sessionID: run, type: .request, flowID: "next", url: "http://parcel.test/next", started: 2)
        let latest = FlowEvent(sessionID: run, type: .request, flowID: "latest", url: "http://parcel.test/latest", started: 3)
        capture.receiveForTesting([early])
        XCTAssertNil(capture.firstNativeTrafficID)
        capture.receiveForTesting([FlowEvent(sessionID: "other-run", type: .request, flowID: "unrelated"),
                                         FlowEvent(sessionID: run, type: .ready), next, latest])
        XCTAssertTrue(context.isCurrent(in: capture))
        XCTAssertEqual(capture.firstNativeTrafficID, "early")
        XCTAssertEqual(capture.nativeTrafficRevealID, "next")
        XCTAssertEqual(store.order, ["next", "latest"])
        XCTAssertEqual(store.scope, domain)
        XCTAssertEqual(store.filter, "my filter")
        XCTAssertNil(store.selectedID)
        let stopID = capture.captureStopID
        capture.stop()
        XCTAssertNotEqual(capture.captureStopID, stopID)
        XCTAssertFalse(context.isCurrent(in: capture))
        XCTAssertNil(capture.firstNativeTrafficID)
    }

    func testFreshStartupKeepsFiltersAppliedBeforeTheEngineIsReady() throws {
        func checkTransition(_ store: FlowStore, preservesFilter: Bool) throws {
            let capture = CaptureSession(store: store, defaults: scratchDefaults(), savedRuleStore: nil)
            let preserve = TrafficWindow.preservesEmptyTrafficView(store)
            let run = capture.startForTesting(.allApps(preserveTrafficView: preserve), socket: try EventSocket())
            defer { capture.stop() }
            store.selectProtocolFilter(.https)
            capture.receiveForTesting([
                FlowEvent(sessionID: run, type: .ready),
                FlowEvent(sessionID: run, type: .request, flowID: "secure", url: "https://example.test/"),
                FlowEvent(sessionID: run, type: .request, flowID: "plain", url: "http://example.test/")
            ])
            XCTAssertEqual(store.query.protocolFilter, preservesFilter ? .https : nil)
            XCTAssertEqual(store.visibleRows.map(\.id), preservesFilter ? ["secure"] : ["secure", "plain"])
        }

        try checkTransition(FlowStore(), preservesFilter: true)
        let previousCapture = FlowStore()
        PreviewFixture.seed(previousCapture)
        try checkTransition(previousCapture, preservesFilter: false)
        let emptyFile = FlowStore()
        try emptyFile.restore(emptyFile.snapshot(), name: "Empty.mitten")
        try checkTransition(emptyFile, preservesFilter: false)
    }

    func testLiveGuideSurvivesApprovalFailureAndRetryInTheSameWindow() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        let original = try EventSocket()
        _ = capture.startForTesting(socket: original, bodies: nil)
        let first = LiveGuideContext(capture)
        await capture.engineExitedForTesting(stderr: "Mitten extension approval failed.\n")
        await eventually("capture to stop", timeout: .seconds(1)) { capture.phase == .idle }
        XCTAssertEqual(capture.issue?.action, .approval)
        XCTAssertTrue(first.isCurrent(in: capture))
        let retry = try EventSocket()
        let retryID = capture.startForTesting(socket: retry, bodies: nil)
        let renewed = LiveGuideContext(capture)
        capture.receiveForTesting([FlowEvent(sessionID: retryID, type: .ready)])
        XCTAssertFalse(first.isCurrent(in: capture))
        XCTAssertTrue(renewed.isCurrent(in: capture))
        capture.closeWindow()
        XCTAssertFalse(renewed.isCurrent(in: capture))
        XCTAssertTrue(LiveGuideContext(capture).isCurrent(in: capture))
    }

    func testLiveGuideServiceKeepsSelectedEndpointAcrossEviction() throws {
        let store = FlowStore(rowLimit: 1)
        let capture = CaptureSession(store: store, savedRuleStore: nil)
        let run = capture.startForTesting(socket: try EventSocket(), bodies: nil)
        defer { capture.stop() }
        func tunnel(_ id: String, _ endpoint: String, started: Double) -> FlowEvent {
            FlowEvent(sessionID: run, type: .tunnel, flowID: id, started: started,
                      origin: .init(pid: 123, path: "/Applications/Parcel.app/Contents/MacOS/Parcel"),
                      destination: endpoint, state: "open", protocol: "tls", key: "parcel.test", port: 8443,
                      sni: "Parcel.Test")
        }
        capture.receiveForTesting([FlowEvent(sessionID: run, type: .ready),
                                         tunnel("selected", "192.0.2.1:8443", started: 1)])
        let selected = try XCTUnwrap(store.flows["selected"])
        let candidate = try XCTUnwrap(GuidedHTTPSCandidate.service(from: selected, session: run))
        XCTAssertEqual(candidate.target, .service(domain: "parcel.test", endpoint: "192.0.2.1:8443"))
        capture.receiveForTesting([tunnel("competing", "192.0.2.2:8443", started: 2)])
        XCTAssertEqual(store.order, ["competing"])
        XCTAssertTrue(capture.acceptsGuidedHTTPS(candidate))
        XCTAssertNotEqual(GuidedHTTPSCandidate.service(from: try XCTUnwrap(store.flows["competing"]), session: run), candidate)
        capture.stop()
        XCTAssertFalse(capture.acceptsGuidedHTTPS(candidate))
    }

    func testLiveGuideRequiresAnExactActiveServiceAndLaterDecodedRequest() throws {
        let defaults = scratchDefaults()
        let saved = DevelopmentServiceGrant(domain: "parcel.test", endpoint: "192.0.2.1:8443",
                                            leafSHA256: String(repeating: "a", count: 64))
        var settings = DevelopmentHTTPSGrants(defaults: defaults)
        settings.services = [saved]
        try settings.save(to: defaults)
        let capture = CaptureSession(store: FlowStore(rowLimit: 1), defaults: defaults, savedRuleStore: nil)
        let run = capture.startForTesting(.allApps(policy: settings.policy()), socket: try EventSocket(), bodies: nil)
        defer { capture.stop() }
        let future = Date().timeIntervalSince1970 + 1
        func request(_ id: String, domain: String = "parcel.test", endpoint: String = "192.0.2.1:8443",
                     started: Double? = nil, session: String? = nil) -> FlowEvent {
            FlowEvent(sessionID: session ?? run, type: .request, flowID: id, method: "POST",
                      url: "https://\(domain):8443/v1/orders", started: started ?? future, destination: endpoint)
        }
        capture.receiveForTesting([FlowEvent(sessionID: run, type: .ready), request("baseline-traffic")])
        XCTAssertFalse(capture.watchGuidedHTTPS(.service(.init(domain: saved.domain, endpoint: saved.endpoint,
                                                               leafSHA256: String(repeating: "b", count: 64))), in: run))
        XCTAssertTrue(capture.watchGuidedHTTPS(.service(saved), in: run))
        capture.receiveForTesting([request("old", started: future - 2),
                                         request("other-run", session: "other"),
                                         request("other-destination", endpoint: "192.0.2.2:8443"),
                                         request("other-name", domain: "other.test"),
                                         FlowEvent(sessionID: run, type: .tunnel, flowID: "raw",
                                                   started: future - 0.1, state: "open")])
        XCTAssertNil(capture.guidedHTTPS?.observedID)
        capture.receiveForTesting([request("matching")])
        XCTAssertEqual(capture.guidedHTTPS?.observedID, "matching")
        XCTAssertEqual(capture.guidedHTTPS?.revealID, "matching")
        capture.receiveForTesting([request("matching-after-eviction", started: future + 1)])
        XCTAssertEqual(capture.guidedHTTPS?.observedID, "matching")
        XCTAssertEqual(capture.guidedHTTPS?.revealID, "matching-after-eviction")
        XCTAssertEqual(capture.store.retainedCount, 1)
        XCTAssertNil(capture.store.selectedID)
        capture.clearGuidedHTTPS()
        XCTAssertTrue(capture.watchGuidedHTTPS(.service(saved), in: run))
        XCTAssertNil(capture.guidedHTTPS?.observedID)
        capture.stop()
        XCTAssertNil(capture.guidedHTTPS)
    }

    func testLocalSetupSuppressesDelayedNativeAutostart() {
        var startup = TrafficStartup()
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: nil))
        startup.useManualCapture()
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: true))
        startup.windowClosed()
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: false, nativeAvailable: true))
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: true))
        startup.windowClosed()
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: true))
        startup = TrafficStartup()
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: false))
        XCTAssertFalse(startup.shouldStart(launched: true, launchedForDocument: false, preview: false,
                                           openingDocument: false, captureOff: false, canStart: true, nativeAvailable: true))
    }

    func testPickedScopeSurvivesLiveStartWithZeroRowsAndRetainsQuery() {
        let target = TargetLabel(name: "Parcel", pid: 9, appIdentity: "bundle:parcel")
        let process = ProcessIdentity(id: 9, parent: 1, startSeconds: 1, startMicros: 0, pidVersion: 1, path: "/Parcel")
        let app = PickedApp(window: 3, process: process, target: target)
        let store = FlowStore()
        store.setFilter("status:4xx")
        let pick = MittenLaunch.AppPick(app: app, filter: store.filter)
        store.begin("live")
        XCTAssertEqual(store.filter, "")
        pick.applyScope(to: store)
        XCTAssertEqual(store.scope, .app(target))
        XCTAssertEqual(store.scopedCount, 0)
        XCTAssertEqual(store.filter, "status:4xx")

        store.setFilter("method:GET")
        pick.applyScope(to: store)
        XCTAssertEqual(store.filter, "method:GET")
    }

    func testWindowBoundsOnDisplaysLeftOfAndAbovePrimary() {
        let primary = CGRect(x: 0, y: 0, width: 1920, height: 1200)
        let left = CGRect(x: -600, y: 50, width: 500, height: 300)
        let above = CGRect(x: 105, y: -500, width: 450, height: 250)
        XCTAssertEqual(WindowAppPicker.appKitFrame(for: left, primaryFrame: primary),
                       CGRect(x: -600, y: 850, width: 500, height: 300))
        XCTAssertEqual(WindowAppPicker.appKitFrame(for: above, primaryFrame: primary),
                       CGRect(x: 105, y: 1450, width: 450, height: 250))
    }

    func testColdFileDeliverySuppressesStartupEvenIfTheReadAlreadyFailed() {
        var startup = TrafficStartup()
        let launch = MittenLaunch()
        launch.application(NSApplication.shared, open: [fixture])
        XCTAssertFalse(shouldStart(&startup, launch))
        XCTAssertEqual(launch.takeDocument()?.url, fixture)
        finishLaunching(launch)
        XCTAssertFalse(shouldStart(&startup, launch))
        launch.windowClosed()
        startup.windowClosed()
        XCTAssertTrue(shouldStart(&startup, launch))
    }

    func testLateFileDeliverySuppressesStartupUntilOrdinaryReopen() {
        var startup = TrafficStartup()
        let launch = MittenLaunch()
        launch.finishLaunching(openApplication: false)
        XCTAssertFalse(shouldStart(&startup, launch, ready: true), "Native readiness cannot authorize a document launch")
        launch.receive(fixture)
        XCTAssertFalse(shouldStart(&startup, launch))
        XCTAssertEqual(launch.takeDocument()?.url, fixture)
        XCTAssertFalse(shouldStart(&startup, launch))
        launch.windowClosed()
        startup.windowClosed()
        XCTAssertTrue(shouldStart(&startup, launch))
    }

    func testPreviewAndRememberedNotNowSkipEveryAutomaticStart() {
        let launch = MittenLaunch()
        finishLaunching(launch)
        var preview = TrafficStartup()
        var deferred = TrafficStartup()
        for _ in 0..<2 {
            XCTAssertFalse(shouldStart(&preview, launch, preview: true))
            XCTAssertFalse(shouldStart(&deferred, launch, off: true))
            preview.windowClosed()
            deferred.windowClosed()
        }
    }

    func testFirstUseWaitsForOrdinaryOpeningAndLateFinderSupersedesIt() {
        var startup = TrafficStartup()
        let launch = MittenLaunch()
        XCTAssertFalse(shouldStart(&startup, launch))
        XCTAssertFalse(launch.ordinaryOpening)
        finishLaunching(launch)
        startup.offerFirstUse(eligible: true, ordinaryOpening: launch.ordinaryOpening, documentOpening: false)
        XCTAssertTrue(startup.showingInvitation)
        XCTAssertFalse(shouldStart(&startup, launch))

        launch.requestParcelSample()
        XCTAssertNotNil(launch.parcelSampleRequest)
        launch.receive(fixture)
        XCTAssertNil(launch.parcelSampleRequest)
        XCTAssertEqual(launch.takeDocument()?.url, fixture)
        XCTAssertTrue(launch.windowOpenedForDocument, "Consumption and a failed read cannot re-enable startup")
        startup.offerFirstUse(eligible: true, ordinaryOpening: true, documentOpening: launch.windowOpenedForDocument)
        XCTAssertFalse(startup.showingInvitation)
        XCTAssertFalse(shouldStart(&startup, launch))
        launch.windowClosed()
        startup.windowClosed()
        startup.offerFirstUse(eligible: true, ordinaryOpening: true, documentOpening: launch.windowOpenedForDocument)
        XCTAssertTrue(startup.showingInvitation)
    }

    func testParcelRemainsAvailableWhenCaptureRequiresARestart() async throws {
        let capture = CaptureSession(savedRuleStore: nil)
        _ = capture.startForTesting(socket: try EventSocket(), bodies: nil)
        await capture.engineExitedForTesting(stderr: "Guarded redirector activation requires a restart.\n")
        await eventually("capture to stop", timeout: .seconds(1)) { capture.phase == .idle }
        XCTAssertEqual(capture.issue?.setupFailure, .restartRequired)
        XCTAssertFalse(capture.canRequestCapture)
        XCTAssertTrue(capture.canOpenParcelSample)
        try capture.openParcelSample(rememberFirstUse: false)
        XCTAssertTrue(capture.isParcelSample)
        XCTAssertEqual(capture.issue?.setupFailure, .restartRequired)
        XCTAssertFalse(capture.canRequestCapture)
    }

    func testFirstUseRequiresAnExplicitDecisionAndPreservesDeferral() throws {
        let defaults = scratchDefaults()
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        XCTAssertTrue(capture.shouldOfferFirstUse)

        defaults.set(true, forKey: CaptureSession.captureOffKey)
        XCTAssertFalse(capture.shouldOfferFirstUse)
        defaults.removeObject(forKey: CaptureSession.captureOffKey)
        XCTAssertTrue(capture.shouldOfferFirstUse)

        capture.skipFirstUse()
        XCTAssertFalse(capture.shouldOfferFirstUse)
        XCTAssertTrue(capture.captureOff)
        XCTAssertTrue(defaults.bool(forKey: CaptureSession.firstUseDecisionKey))
        let reopened = CaptureSession(defaults: defaults, savedRuleStore: nil)
        XCTAssertFalse(reopened.shouldOfferFirstUse)
        XCTAssertTrue(reopened.captureOff)
    }

    func testBundledParcelOpensOfflineAndComparesTheChangedQuantity() async throws {
        let defaults = scratchDefaults()
        let capture = CaptureSession(defaults: defaults, savedRuleStore: nil)
        let launch = MittenLaunch()
        launch.windowAppeared(capture)
        launch.setWindowHasModal(true)
        XCTAssertFalse(launch.canOpenParcelSample)
        launch.setWindowHasModal(false)
        XCTAssertTrue(launch.canOpenParcelSample)
        try capture.openParcelSample(rememberFirstUse: true)
        XCTAssertTrue(capture.isParcelSample)
        XCTAssertTrue(capture.captureOff)
        XCTAssertTrue(defaults.bool(forKey: CaptureSession.firstUseDecisionKey))
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertNil(capture.extensionActivation)
        XCTAssertNil(capture.engineControl)
        XCTAssertNil(capture.store.sessionID)
        XCTAssertNil(capture.store.bodies)
        XCTAssertFalse(launch.canPickApp)

        let original = try XCTUnwrap(capture.store.selected)
        XCTAssertEqual(original.status, 422)
        XCTAssertEqual(original.request.body?.text, #"{"quantity":0}"#)
        XCTAssertTrue(original.response.body?.text?.contains("quantity must be positive") == true)
        capture.store.selectOriginal(CaptureSession.parcelReplayID)
        let replay = try XCTUnwrap(capture.store.selected)
        XCTAssertEqual(replay.status, 201)
        XCTAssertEqual(replay.replayOf, original.id)
        XCTAssertEqual(replay.request.body?.text, #"{"quantity":12}"#)
        let comparison = try XCTUnwrap(ResponseComparison(replay: replay, in: capture.store))
        XCTAssertEqual(comparison.statusChange, "Changed")
        guard case .changed = try await comparison.bodies.compare() else {
            return XCTFail("Expected a diff of the retained Parcel responses")
        }
        XCTAssertEqual(comparison.original.body, .retained(try XCTUnwrap(original.response.body?.text)))
        XCTAssertEqual(comparison.replay.body, .retained(try XCTUnwrap(replay.response.body?.text)))
        XCTAssertTrue(replay.response.body?.text?.contains(#""quantity": 12"#) == true)

        do {
            try await capture.openCapture(from: fixture)
            XCTFail("Expected the missing file to fail")
        } catch { XCTAssertTrue(capture.isParcelSample) }
        let url = try XCTUnwrap(Bundle.main.url(forResource: "Parcel Sample", withExtension: "mitten"))
        try await capture.openCapture(from: url)
        XCTAssertFalse(capture.isParcelSample, "An ordinary file open restores ordinary inspector actions")
        XCTAssertTrue(capture.captureOff)
    }

    func testDeferredFinderOpenRemembersTheReceivingWindowAndPresentation() throws {
        let launch = MittenLaunch()
        finishLaunching(launch)
        let capture = CaptureSession()
        launch.windowAppeared(capture)
        launch.receive(fixture)
        let original = try XCTUnwrap(launch.document?.context)
        XCTAssertTrue(capture.acceptsFileOpen(original))

        PreviewFixture.seed(capture.store)
        XCTAssertFalse(capture.acceptsFileOpen(original))
        launch.windowClosed()
        capture.closeWindow()
        XCTAssertNil(launch.document)
        XCTAssertFalse(capture.acceptsFileOpen(original))

        launch.receive(fixture)
        launch.windowAppeared(capture)
        let reopened = try XCTUnwrap(launch.takeDocument())
        XCTAssertEqual(reopened.url, fixture)
        XCTAssertNil(reopened.context, "A file delivered with the window closed belongs to the window it opens")
    }

    func testDamagedExtensionPreflightCarriesItsPanelCategory() {
        let absent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        XCTAssertThrowsError(try CaptureRuntime.verifyEmbeddedExtension(in: absent)) { error in
            let issue = error as? CaptureIssue
            XCTAssertEqual(issue?.action, .signedBuild)
            XCTAssertEqual(issue?.setupFailure, .damaged)
        }
    }

    func testNotNowStopsTheCurrentAttemptAndExplicitStartClearsIt() async throws {
        let defaults = scratchDefaults()
        let capture = CaptureSession(defaults: defaults)
        let socket = try EventSocket()
        _ = capture.startForTesting(socket: socket, bodies: nil)
        XCTAssertEqual(capture.phase, .starting)
        let launch = MittenLaunch()
        launch.windowAppeared(capture)
        XCTAssertFalse(launch.canOpenParcelSample)
        XCTAssertThrowsError(try capture.openParcelSample(rememberFirstUse: false))
        launch.windowClosed()
        capture.deferCapture()
        XCTAssertFalse(launch.canOpenParcelSample, "Closing the inspector does not clear pending capture shutdown")
        XCTAssertTrue(capture.captureOff)
        await eventually("capture to stop", timeout: .seconds(1)) { capture.phase == .idle }
        XCTAssertTrue(launch.canOpenParcelSample)

        let reopened = CaptureSession(defaults: defaults)
        XCTAssertTrue(reopened.captureOff)
        reopened.startCapture()
        defer { reopened.stop() }
        XCTAssertFalse(reopened.captureOff)
        XCTAssertNil(defaults.object(forKey: CaptureSession.captureOffKey))
        XCTAssertEqual(reopened.phase, .starting)
        XCTAssertEqual(reopened.allAppsStarts.count, 1)
    }

    func testSetupPanelUsesObservedStartupAndFailureCategories() {
        typealias Panel = CaptureSetupPanel.State
        typealias Action = CaptureSetupPanel.Action
        let startupCases: [(EngineMessages.Startup?, Panel, [Action])] = [
            (nil, .starting(.engine), []),
            (.extensionPending, .extensionApproval, [.settings, .deferCapture]),
            (.extensionReady, .starting(.extensionReady), []),
            (.proxyPending, .proxyApproval, [.deferCapture]),
            (.proxyStarting, .starting(.routing), [])
        ]
        for (startup, panel, actions) in startupCases {
            let result = Panel.current(phase: .starting, startup: startup, failure: nil, activation: nil,
                                       captureOff: false, showingFile: false)
            XCTAssertEqual(result, panel)
            XCTAssertEqual(result?.actions, actions)
        }
        let installCases: [(CaptureSession.ExtensionActivation, Panel, [Action])] = [
            (.requesting, .starting(.installingExtension), []),
            (.approvalNeeded, .extensionApproval, [.settings, .deferCapture]),
            (.canceling, .starting(.cancelingExtension), [])
        ]
        for (activation, panel, actions) in installCases {
            let result = Panel.current(phase: .idle, startup: nil, failure: nil, activation: activation,
                                       captureOff: false, showingFile: false)
            XCTAssertEqual(result, panel)
            XCTAssertEqual(result?.actions, actions)
        }
        let failureCases: [(CaptureIssue.SetupFailure, [Action])] = [
            (.applicationsFolder, [.finder]), (.proxyConfiguration, [.retry, .networkSettings]),
            (.activation(13), [.retry]), (.damaged, [.finder]), (.policyBlocked, []), (.restartRequired, [])
        ]
        for (failure, actions) in failureCases {
            let result = Panel.current(phase: .idle, startup: .proxyPending, failure: failure, activation: nil,
                                       captureOff: false, showingFile: false)
            XCTAssertEqual(result, .failed(failure))
            XCTAssertEqual(result?.actions, actions)
        }
        XCTAssertTrue(Panel.failed(.activation(13)).title.contains("(error 13)"))
        XCTAssertEqual(Panel.current(phase: .stopping, startup: .extensionPending, failure: nil, activation: nil,
                                     captureOff: true, showingFile: false), .off)
        XCTAssertEqual(Panel.off.actions, [.start])
        XCTAssertNil(Panel.current(phase: .idle, startup: nil, failure: nil, activation: nil,
                                   captureOff: true, showingFile: true))
    }

    func testWaitingForACompletedRunDoesNotStopItsReplacement() async {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let previous = capture.beginRun()
        capture.stop()
        XCTAssertEqual(capture.phase, .idle)
        let replacement = capture.beginRun()
        defer {
            capture.stop()
            for waiter in previous.stopped { waiter.resume() }
            previous.stopped.removeAll()
        }
        let returned = expectation(description: "The stale stop waiter returned")
        Task {
            await capture.waitForStop(previous)
            returned.fulfill()
        }
        await fulfillment(of: [returned], timeout: 1)
        XCTAssertTrue(capture.run === replacement)
        XCTAssertFalse(replacement.ended)
    }

    func testWaitingForTheCurrentStoppingRunStillWaitsForSettlement() async {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        let run = capture.beginRun()
        run.cancelPreparation = {}
        capture.stop()
        XCTAssertEqual(capture.phase, .stopping)
        let returned = expectation(description: "The current stop waiter returned after settlement")
        var settled = false
        Task {
            await capture.waitForStop(run)
            XCTAssertTrue(settled)
            returned.fulfill()
        }
        await eventually("the stop waiter to register") { !run.stopped.isEmpty }
        XCTAssertEqual(capture.phase, .stopping)
        run.cancelPreparation = nil
        settled = true
        capture.complete(run)
        await fulfillment(of: [returned], timeout: 1)
        XCTAssertEqual(capture.phase, .idle)
    }

    func testConfirmedOpenWaitsForStopAndKeepsRetainedRowsOnReadError() async throws {
        let readStarted = expectation(description: "Read after the active run stops")
        let gate = DispatchSemaphore(value: 0)
        let capture = CaptureSession(readCapture: { _, _, _ in
            readStarted.fulfill()
            _ = gate.wait(timeout: .now() + 5)
            throw CaptureFileError.invalid
        })
        PreviewFixture.seed(capture.store)
        let presentation = capture.store.presentationID
        _ = capture.startForTesting(socket: try EventSocket(), bodies: nil)
        do {
            try await capture.openCapture(from: fixture)
            XCTFail("An unconfirmed open replaced a starting run")
        } catch { }
        XCTAssertEqual(capture.phase, .starting)

        let opening = Task { try await capture.openCapture(from: fixture, stoppingCapture: true) }
        await fulfillment(of: [readStarted], timeout: 5)
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(capture.store.presentationID, presentation)
        XCTAssertTrue(capture.fileBusy)
        XCTAssertThrowsError(try capture.openParcelSample(rememberFirstUse: false))
        gate.signal()
        do { try await opening.value; XCTFail("Opened an invalid capture") } catch { }
        XCTAssertEqual(capture.phase, .idle)
        XCTAssertEqual(capture.store.presentationID, presentation)
        XCTAssertEqual(capture.store.retainedCount, 40)
        XCTAssertFalse(capture.fileBusy)
    }

    func testLateReadCannotRestoreIntoAReopenedWindow() async throws {
        let readStarted = expectation(description: "Read in progress")
        let gate = DispatchSemaphore(value: 0)
        let file = FlowStore().snapshot()
        let capture = CaptureSession(readCapture: { _, _, _ in
            readStarted.fulfill()
            guard gate.wait(timeout: .now() + 5) == .success else { throw CaptureFileError.changed }
            return .init(capture: file)
        })
        let window = capture.windowGeneration
        let opening = Task { try await capture.openCapture(from: fixture, inWindow: window) }
        await fulfillment(of: [readStarted], timeout: 5)
        capture.closeWindow()
        PreviewFixture.seed(capture.store)
        let replacement = capture.store.presentationID
        gate.signal()
        do { try await opening.value; XCTFail("A stale read replaced the new window") } catch { }
        XCTAssertEqual(capture.store.presentationID, replacement)
        XCTAssertEqual(capture.store.retainedCount, 40)
        XCTAssertFalse(capture.fileBusy)
    }
}
