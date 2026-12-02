import XCTest
@testable import CCRemoteKit

private func target(_ cwd: String, machine: String = "m") -> ProjectTarget {
    ProjectTarget(machineId: machine, machineName: machine, cwd: cwd, label: "x", lastModified: 0, mine: true)
}

final class ProjectTargetWithinTests: XCTestCase {
    func testSameFolderAndNestedFolderMatch() {
        XCTAssertTrue(target("/srv/app").isWithin(machineId: "m", root: "/srv/app"))
        XCTAssertTrue(target("/srv/app/").isWithin(machineId: "m", root: "/srv/app"))
        XCTAssertTrue(target("/srv/app/sub").isWithin(machineId: "m", root: "/srv/app"))
    }

    func testSiblingWithSharedPrefixAndOtherMachineDoNotMatch() {
        XCTAssertFalse(target("/srv/app2").isWithin(machineId: "m", root: "/srv/app"))
        XCTAssertFalse(target("/srv").isWithin(machineId: "m", root: "/srv/app"))
        XCTAssertFalse(target("/srv/app", machine: "other").isWithin(machineId: "m", root: "/srv/app"))
    }

    func testWindowsPathsMatchAcrossSlashesAndCase() {
        XCTAssertTrue(target(#"C:\Work\App"#).isWithin(machineId: "m", root: #"c:\work\app"#))
        XCTAssertTrue(target(#"C:\work\app\sub"#).isWithin(machineId: "m", root: #"C:\work\app\"#))
        XCTAssertFalse(target(#"C:\work\app2"#).isWithin(machineId: "m", root: #"C:\work\app"#))
    }

    func testUncPathsAreCaseInsensitive() {
        XCTAssertTrue(target(#"\\Server\Share\App\sub"#).isWithin(machineId: "m", root: #"\\server\share\app"#))
        XCTAssertTrue(target("//SERVER/Share/App").isWithin(machineId: "m", root: "//server/share/app"))
        XCTAssertFalse(target(#"\\server\share\app2"#).isWithin(machineId: "m", root: #"\\server\share\app"#))
    }
}

final class WorkspaceRoleLabelTests: XCTestCase {
    func testRolesAreRussianAndUnknownStaysVerbatim() {
        XCTAssertEqual(WorkspaceRoleLabel.text("owner"), "владелец")
        XCTAssertEqual(WorkspaceRoleLabel.text("manager"), "менеджер")
        XCTAssertEqual(WorkspaceRoleLabel.text("member"), "участник")
        XCTAssertEqual(WorkspaceRoleLabel.text("auditor"), "auditor")
    }
}

@MainActor
final class AuthRejectedTests: XCTestCase {
    func testHttp401OnUpgradeRaisesAuthRejectedAtOnce() async {
        let h = ClientHarness()
        defer { h.clean() }
        h.client.connect(endpoint: h.endpoint, token: "stale")
        h.sockets.last!.handshakeStatus = 401
        h.sockets.last!.cancel()   // the receive loop fails before any frame
        await h.settle()
        XCTAssertTrue(h.client.authRejected)
        XCTAssertTrue(h.client.authWarning)
    }

    func test403IsNotAnAuthRejection() async {
        let h = ClientHarness()
        defer { h.clean() }
        h.client.connect(endpoint: h.endpoint, token: "alice")
        h.sockets.last!.handshakeStatus = 403
        h.sockets.last!.cancel()
        await h.settle()
        XCTAssertFalse(h.client.authRejected)
    }

    func testPlainDropWithoutStatusIsNotAnAuthRejection() async {
        let h = ClientHarness()
        defer { h.clean() }
        h.client.connect(endpoint: h.endpoint, token: "alice")
        h.sockets.last!.cancel()
        await h.settle()
        XCTAssertFalse(h.client.authRejected)
    }

    func testFirstFrameClearsRejection() async {
        let h = ClientHarness()
        defer { h.clean() }
        h.client.connect(endpoint: h.endpoint, token: "stale")
        h.sockets.last!.handshakeStatus = 401
        h.sockets.last!.cancel()
        await h.settle()
        XCTAssertTrue(h.client.authRejected)
        h.client.retryConnection()
        h.sockets.last!.feed(#"{"type":"snapshot","machines":[],"activeRuns":[]}"#)
        await h.settle()
        XCTAssertFalse(h.client.authRejected)
    }
}
