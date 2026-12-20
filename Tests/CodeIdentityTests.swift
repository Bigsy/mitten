import Security
import XCTest
@testable import Mitten

/// CodeIdentity in Mitten/Capture/Runtime.swift: one place for the signing identities.
final class CodeIdentityTests: XCTestCase {
    func testTheRequirementMatchesTheReleaseScripts() {
        XCTAssertEqual(CodeIdentity.requirement(for: "com.example.Tool"),
                       #"identifier "com.example.Tool" and anchor apple generic and certificate leaf[subject.OU] = "HD342US4ZN""#)
        XCTAssertEqual(CodeIdentity.hostID, "com.hedworth.Mitten")
        XCTAssertEqual(CaptureRuntime.extensionID, "com.hedworth.Mitten.NetworkExtension")
        XCTAssertTrue(CodeIdentity.extensionID.hasPrefix(CodeIdentity.hostID + "."))
    }

    func testEveryRequirementMittenBuildsCompiles() {
        let host = CodeIdentity.requirement(for: CodeIdentity.hostID)
        for text in [host, CodeIdentity.requirement(for: CodeIdentity.extensionID),
                     CodeIdentity.developerIDRequirement(for: CodeIdentity.hostID),
                     CodeIdentity.developerIDRequirement(for: CodeIdentity.extensionID),
                     host + " and " + CodeIdentity.developerIDIntermediate + " and " + CodeIdentity.developerIDLeaf] {
            var requirement: SecRequirement?
            XCTAssertEqual(SecRequirementCreateWithString(text as CFString, [], &requirement), errSecSuccess, text)
        }
    }
}
