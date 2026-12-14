import Foundation
import XCTest
@testable import GWMKit

final class SharedContainerResolutionTests: ServiceTestCase {
    private let configured = "group.com.gwm.ibeacon"
    private var namespaceRoot: URL {
        layout.root.appendingPathComponent(SharedContainer.namespace, isDirectory: true)
    }

    private func pair(_ groups: Set<String>,
                      team: String = "Y7S64Z3J9U") -> (SharedContainer.Grants, SharedContainer.Grants) {
        (SharedContainer.Grants(bundleID: "com.gwm.ibeacon", team: team, groups: groups),
         SharedContainer.Grants(bundleID: "com.gwm.ibeacon.CarKeyWidget", team: team, groups: groups))
    }

    func testSharedCertificateGroupsAreChosenInOrderAndOnce() throws {
        let groups: Set = ["group.db27e36704266dc0.5", "group.db27e36704266dc0.1", "group.db27e36704266dc0.3"]
        let (host, widget) = pair(groups)
        var probes: [String] = []
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            probes.append(name)
            return groups.contains(name) ? self.layout.root : nil
        }
        XCTAssertEqual(selected.report?.candidates,
                       [configured, "group.db27e36704266dc0.1", "group.db27e36704266dc0.3",
                        "group.db27e36704266dc0.5", "group.com.gwm.ibeacon.Y7S64Z3J9U"])
        XCTAssertEqual(probes, [configured, "group.db27e36704266dc0.1", "group.db27e36704266dc0.3",
                                "group.db27e36704266dc0.5", "group.com.gwm.ibeacon.Y7S64Z3J9U"])
        XCTAssertEqual(selected.report?.attempts.map(\.group), [configured, "group.db27e36704266dc0.1"])
        XCTAssertEqual(selected.report?.notes, [])
    }

    func testMixedEvidenceCoversSignatureOnOneSideAndProfileOnTheOther() throws {
        let shared = "group.db27e36704266dc0.2"
        let host = SharedContainer.Grants(bundleID: "com.gwm.ibeacon", team: "Y7S64Z3J9U",
                                          signatureGroups: [shared], profileGroups: nil)
        let widget = SharedContainer.Grants(bundleID: "com.gwm.ibeacon.CarKeyWidget", team: "Y7S64Z3J9U",
                                            signatureGroups: nil, profileGroups: [shared])
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            name == shared ? self.layout.root : nil
        }
        XCTAssertEqual(selected.group, shared)
        XCTAssertEqual(selected.groupSource, .mixed)
        XCTAssertEqual(selected.report?.notes.count, 2)
    }

    func testExistingInstallationWinsBeforeTheConfiguredGroup() throws {
        let shared = "group.db27e36704266dc0.4"
        let previous = layout.directory("previous")
        let namespaced = previous.appendingPathComponent(SharedContainer.namespace, isDirectory: true)
        try layout.ensureDirectory(namespaced)
        try Data("{}".utf8).write(to: namespaced.appendingPathComponent(StorageSelection.installation))
        let (host, widget) = pair([configured, shared])
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            name == configured ? self.layout.root : previous
        }
        XCTAssertEqual(selected.group, shared)
        XCTAssertEqual(selected.root, namespaced)
        XCTAssertEqual(selected.report?.attempts.map(\.group), [shared])
    }

    func testInvalidConfiguredNameFailsWithoutAnyLookup() throws {
        let (host, widget) = pair([])
        XCTAssertThrowsError(try SharedContainer.resolve(configured: "com.gwm.ibeacon", host: host, widget: widget) { _ in
            XCTFail("Unexpected container lookup")
            return nil
        }) { XCTAssertEqual(($0 as? SharedContainer.Failure)?.reason, .noCommonGroup) }
    }

    func testNamespaceKeepsEveryWrittenFileOutOfTheContainerRoot() throws {
        let shared = "group.db27e36704266dc0.5"
        let (host, widget) = pair([shared])
        let selected = try SharedContainer.resolve(configured: configured, host: host, widget: widget) { name in
            name == shared ? self.layout.root : nil
        }
        try AtomicJSONStore(layout: selected).save("synthetic", to: StorageSelection.installation)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: namespaceRoot.appendingPathComponent(StorageSelection.installation).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: layout.url(StorageSelection.installation).path))
    }
}
