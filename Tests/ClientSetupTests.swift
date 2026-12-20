import Foundation
import XCTest
@testable import Mitten

final class ClientSetupTests: XCTestCase {
    func testOnlyUnambiguousHTTPSOriginsAreAccepted() throws {
        let origin = try XCTUnwrap(ClientSetup.Origin("https://API.Parcel.test:443/"))
        XCTAssertEqual(origin.url, "https://api.parcel.test")
        XCTAssertEqual(origin.port, 443)
        XCTAssertTrue(origin.ordinaryWebRoute)
        XCTAssertEqual(ClientSetup.Origin("https://localhost:65535")?.port, 65535)
        for value in ["https://[::1]", "https://127.0.0.1:443", "https://[2001:db8::1]:7443"] {
            let literal = try XCTUnwrap(ClientSetup.Origin(value))
            XCTAssertTrue(literal.isIP)
            XCTAssertNil(ClientSetup.guide(runtime: .node, origin: literal, context: .preview).command)
        }
        for value in ["http://example.test", "https://", "https://x@host", "https://user:password@host",
                      "https://h/?a=1", "https://h/path", "https://h#", "https://h:0", "https://h:01",
                      "https://h:65536", "https://a..b", "https://h.", "https://-h", "https://h-.test",
                      "https://127.1", "https://0x7f000001", "https://010.0.0.1", "https://999.0.0.1",
                      "https://[::1%25lo0]", "https://%65xample.test", "https://h\n", "https://é.test",
                      "https://h';echo", "https://h$(id)", "https://h\\foo", " https://h", "https://a\tb"] {
            XCTAssertNil(ClientSetup.Origin(value), value)
        }
        XCTAssertTrue(ClientSetup.Runtime.node.matches(" Fetch "))
        XCTAssertTrue(ClientSetup.Runtime.node.matches("NODEJS"))
        XCTAssertFalse(ClientSetup.Runtime.curl.matches("node"))
    }

    func testCommandsRequireLiveConfirmedPeerAndUseOnlyPublicTrustAfterApproval() throws {
        let local = try XCTUnwrap(ClientSetup.Origin("https://localhost:7443"))
        for runtime in ClientSetup.Runtime.allCases {
            for state in ["idle", "starting", "stopping", "paused", "stopped", "failed", "offline", "ready"] {
                let ctx = ClientSetup.Context(mode: .listener, state: state, approved: true, peer: .init(port: 2345, password: true))
                XCTAssertNil(ClientSetup.guide(runtime: runtime, origin: local, context: ctx).command)
            }
            var ctx = ClientSetup.Context(mode: .listener, state: "live", approved: false)
            XCTAssertNil(ClientSetup.guide(runtime: runtime, origin: local, context: ctx).command)
            for password in [false, true] {
                ctx.peer = .init(port: 2345, password: password)
                let tunnel = try XCTUnwrap(ClientSetup.guide(runtime: runtime, origin: local, context: ctx).command)
                XCTAssertFalse(tunnel.contains("mitmproxy-ca"))
                let approved = ClientSetup.Context(mode: .listener, state: "live", approved: true, peer: ctx.peer)
                let guide = ClientSetup.guide(runtime: runtime, origin: local, context: approved)
                let command = try XCTUnwrap(guide.command)
                XCTAssertTrue(command.contains(CaptureRuntime.certificate))
                for probe in [command, tunnel] {
                    for expected in ["env -i", "X-Mitten-Probe", "uuidgen", local.url + "/", "127.0.0.1:2345"] {
                        XCTAssertTrue(probe.contains(expected))
                    }
                    for forbidden in ["MITTEN_GRANT", CaptureCertificate.signingFile, "--insecure",
                                      "NODE_TLS_REJECT_UNAUTHORIZED", " --location"] {
                        XCTAssertFalse(probe.contains(forbidden))
                    }
                    if runtime == .curl {
                        XCTAssertEqual(probe.contains("--proxy-user mitten"), password)
                        XCTAssertTrue(probe.contains("/usr/bin/curl -q"))
                    } else {
                        XCTAssertEqual(probe.contains("read -rs"), password)
                        XCTAssertEqual(probe.contains("mitten:$pw@"), password)
                        XCTAssertTrue(probe.contains("--use-env-proxy"))
                        XCTAssertTrue(guide.configuration?.contains("24.5") == true)
                    }
                }
            }
        }
    }

    func testJavaProbeRequiresAnEligibleListenerAndScopesCredentialsAndTrust() throws {
        let local = try XCTUnwrap(ClientSetup.Origin("https://localhost:18443"))
        let tool = ClientSetup.Tool.java
        let peer = ClientSetup.Context.Peer(port: 2345, password: true)
        for mode in [ClientSetup.Context.Mode.project, .offline] {
            XCTAssertNil(tool.guide(origin: local, context: .init(mode: mode, state: "live", approved: true, peer: peer)).command)
        }
        for state in ["idle", "paused", "starting", "stopping"] {
            XCTAssertNil(tool.guide(origin: local, context: .init(mode: .listener, state: state, approved: true, peer: peer)).command)
        }
        XCTAssertNil(tool.guide(origin: local, context: .init(mode: .listener, state: "live", approved: true)).command)
        let ip = try XCTUnwrap(ClientSetup.Origin("https://127.0.0.1"))
        XCTAssertNil(tool.guide(origin: ip, context: .preview).command)
        let all = ClientSetup.Context(mode: .allApps, state: "live", approved: true, peer: peer)
        XCTAssertNil(tool.guide(origin: try XCTUnwrap(ClientSetup.Origin("https://api.parcel.test")), context: all).command)
        XCTAssertNotNil(tool.guide(origin: local, context: all).command)
        for password in [false, true] {
            for approved in [false, true] {
                let context = ClientSetup.Context(mode: .listener, state: "live", approved: approved,
                                                  peer: .init(port: 2345, password: password))
                let command = try XCTUnwrap(tool.guide(origin: local, context: context).command)
                for token in ["env -i", "127.0.0.1", "2345", local.url + "/", "X-Mitten-Probe",
                              "SNIHostName", "Redirect.NEVER", "ProxySelector.of", "mktemp"] {
                    XCTAssertTrue(command.contains(token), token)
                }
                XCTAssertEqual(command.contains("readPassword"), password)
                XCTAssertEqual(command.contains("RequestorType.PROXY"), password)
                XCTAssertEqual(command.contains(CaptureRuntime.certificate), approved)
                XCTAssertFalse(command.contains(CaptureCertificate.signingFile))
                XCTAssertFalse(command.contains("disableHostnameVerification"))
            }
        }
    }

    func testPreferAllAppsForOrdinaryPortsAndKeepProjectsSeparate() throws {
        let localhost = try XCTUnwrap(ClientSetup.Origin("https://localhost:8443"))
        let peer = ClientSetup.Context.Peer(port: 22442, password: false)
        let all = ClientSetup.Context(mode: .allApps, state: "live", approved: true, peer: peer)
        let standard = try XCTUnwrap(ClientSetup.Origin("https://api.example.test:8443"))
        let guide = ClientSetup.guide(runtime: .curl, origin: standard, context: all)
        XCTAssertNil(guide.command)
        XCTAssertTrue(guide.route.contains("All Apps"))
        XCTAssertNotNil(ClientSetup.guide(runtime: .curl, origin: localhost, context: all).command)
        let project = ClientSetup.Context(mode: .project, state: "live", approved: nil, projectOrigins: [localhost])
        let direct = ClientSetup.guide(runtime: .curl, origin: localhost, context: project)
        XCTAssertNil(direct.command)
        XCTAssertTrue(direct.trust.contains("project"))
        XCTAssertTrue(ClientSetup.guide(runtime: .node, origin: standard, context: project).nextStep.contains("Confirm"))
    }

    @MainActor
    func testGuideFollowsSessionReadinessPolicyAndStopWithoutLeakingPassword() throws {
        let capture = CaptureSession(defaults: scratchDefaults(), savedRuleStore: nil)
        defer { capture.stop() }
        let origin = try XCTUnwrap(ClientSetup.Origin("https://localhost:1234"))
        func guide() -> ClientSetup.Guide {
            ClientSetup.guide(runtime: .node, origin: origin, context: .init(capture: capture, host: origin.host))
        }
        XCTAssertNil(guide().command)
        let id = capture.startForTesting(.proxyListener(port: 21234), socket: try EventSocket())
        XCTAssertNil(guide().command)
        capture.receiveForTesting([FlowEvent(sessionID: id, type: .ready, mode: "proxyListener", listenerPort: 21234)])
        XCTAssertTrue(try XCTUnwrap(guide().command).contains("127.0.0.1:21234"))
        guard case .password(let secret) = capture.listener?.access else { return XCTFail("Expected protected listener") }
        XCTAssertFalse(String(describing: guide()).contains(secret))
        XCTAssertFalse(try XCTUnwrap(guide().command).contains("NODE_EXTRA_CA_CERTS"))
        capture.currentPolicy?.httpsDomains = [origin.host]
        XCTAssertTrue(try XCTUnwrap(guide().command).contains("NODE_EXTRA_CA_CERTS"))
        capture.currentPolicy?.paused = true
        XCTAssertNil(guide().command)
        capture.currentPolicy?.paused = false
        capture.listenerCommandInFlight = true
        XCTAssertNil(guide().command)
        capture.listenerCommandInFlight = false
        capture.stop()
        XCTAssertNil(guide().command)
        XCTAssertFalse(guide().route.contains("21234"))
    }
}
