import Foundation
import XCTest
@testable import GWMKit

final class ProvisioningProfileTests: ServiceTestCase {
    private func profile(_ entitlements: [String: Any], extra: [String: Any] = [:]) throws -> URL {
        var values: [String: Any] = ["Name": "synthetic", "Entitlements": entitlements]
        values.merge(extra) { _, new in new }
        let list = try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
        // A real profile is a CMS envelope: the reader must find the bounded plist inside any bytes.
        var data = Data("cms-envelope".utf8)
        data.append(list)
        data.append(Data("trailer".utf8))
        let url = layout.url(ProvisioningProfile.embeddedName)
        try data.write(to: url)
        return url
    }

    func testReadsGroupsAndTeam() throws {
        let url = try profile([
            "application-identifier": "Y7S64Z3J9U.app.shared.certificate",
            "com.apple.developer.team-identifier": "Y7S64Z3J9U",
            "com.apple.security.application-groups": [
                "group.db27e36704266dc0.1", "group.db27e36704266dc0.2", "not-a-group"
            ]
        ])
        let parsed = try XCTUnwrap(ProvisioningProfile.read(at: url))
        XCTAssertEqual(parsed.groups, ["group.db27e36704266dc0.1", "group.db27e36704266dc0.2"])
        XCTAssertEqual(parsed.teamIdentifier, "Y7S64Z3J9U")
    }

    func testProfileWithoutAppGroupsAuthorizesNothing() throws {
        let url = try profile(["application-identifier": "TEAM.bundle"])
        let parsed = try XCTUnwrap(ProvisioningProfile.read(at: url))
        XCTAssertTrue(parsed.groups.isEmpty)
        XCTAssertNil(parsed.teamIdentifier)
    }

    func testUnreadableProfilesReturnNil() throws {
        let url = layout.url("broken.mobileprovision")
        try Data("no plist here".utf8).write(to: url)
        XCTAssertNil(ProvisioningProfile.read(at: url))
        let list = try PropertyListSerialization.data(fromPropertyList: ["Name": "synthetic"] as [String: Any],
                                                      format: .xml, options: 0)
        var envelope = Data("envelope".utf8)
        envelope.append(list)
        try envelope.write(to: url)
        XCTAssertNil(ProvisioningProfile.read(at: url))
        XCTAssertNil(ProvisioningProfile.read(at: layout.url("missing.mobileprovision")))
    }

    func testGroupNamesRejectNonGroupIdentifiers() {
        XCTAssertTrue(SharedContainer.isValidGroupName("group.db27e36704266dc0.1"))
        XCTAssertTrue(SharedContainer.isValidGroupName("group.com.gwm.ibeacon"))
        XCTAssertFalse(SharedContainer.isValidGroupName("com.gwm.ibeacon"))
        XCTAssertFalse(SharedContainer.isValidGroupName("group."))
        XCTAssertFalse(SharedContainer.isValidGroupName("group.a..b"))
        XCTAssertFalse(SharedContainer.isValidGroupName("group.a/b"))
        XCTAssertFalse(SharedContainer.isValidGroupName("group." + String(repeating: "a", count: 300)))
    }
}
