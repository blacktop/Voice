import ServiceManagement
import XCTest

@testable import VoicePlatform

@MainActor
final class LaunchAtLoginTests: XCTestCase {
    func testStateFollowsTheSystemStatus() {
        let system = FakeLoginItem()
        let launchAtLogin = LaunchAtLogin(service: system)
        let cases: [(SMAppService.Status, LaunchAtLogin.State)] = [
            (.notRegistered, .off), (.enabled, .on),
            (.requiresApproval, .needsApproval), (.notFound, .off),
        ]
        for (status, state) in cases {
            system.status = status
            launchAtLogin.refresh()
            XCTAssertEqual(launchAtLogin.state, state, "\(status)")
        }
    }

    func testTurningOnRegistersAndTurningOffUnregisters() {
        let system = FakeLoginItem()
        let launchAtLogin = LaunchAtLogin(service: system)

        launchAtLogin.isEnabled = true
        XCTAssertEqual(launchAtLogin.state, .on)
        launchAtLogin.isEnabled = false
        XCTAssertEqual(launchAtLogin.state, .off)

        XCTAssertEqual(system.calls, ["register", "unregister"])
        XCTAssertNil(launchAtLogin.errorMessage)
    }

    func testAChangeMadeInSystemSettingsIsNotRepeated() {
        let system = FakeLoginItem()
        let launchAtLogin = LaunchAtLogin(service: system)

        system.status = .enabled
        launchAtLogin.isEnabled = true
        system.status = .notRegistered
        launchAtLogin.isEnabled = false

        XCTAssertEqual(system.calls, [])
        XCTAssertNil(launchAtLogin.errorMessage)
    }

    func testTurningOffAnItemAwaitingApprovalUnregistersIt() {
        let system = FakeLoginItem()
        system.status = .requiresApproval
        let launchAtLogin = LaunchAtLogin(service: system)
        XCTAssertTrue(launchAtLogin.isEnabled)

        launchAtLogin.isEnabled = false

        XCTAssertEqual(system.calls, ["unregister"])
        XCTAssertEqual(launchAtLogin.state, .off)
    }

    func testAFailedChangeReportsItAndKeepsTheSystemState() {
        let system = FakeLoginItem()
        system.failure = NSError(
            domain: "test", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        let launchAtLogin = LaunchAtLogin(service: system)

        launchAtLogin.isEnabled = true

        XCTAssertEqual(launchAtLogin.state, .off)
        let message = launchAtLogin.errorMessage ?? ""
        XCTAssertTrue(message.contains("turn on"), message)
        XCTAssertTrue(message.contains("Operation not permitted"), message)

        system.failure = nil
        launchAtLogin.isEnabled = true
        XCTAssertEqual(launchAtLogin.state, .on)
        XCTAssertNil(launchAtLogin.errorMessage)
    }

    func testAnErrorIsDroppedOnceTheUserFixesItInSystemSettings() {
        let system = FakeLoginItem()
        system.failure = NSError(domain: "test", code: 1)
        let launchAtLogin = LaunchAtLogin(service: system)
        launchAtLogin.isEnabled = true
        launchAtLogin.refresh()
        XCTAssertNotNil(launchAtLogin.errorMessage)

        system.status = .enabled
        launchAtLogin.refresh()

        XCTAssertEqual(launchAtLogin.state, .on)
        XCTAssertNil(launchAtLogin.errorMessage)
    }
}

/// Stands in for Voice's real login item so tests leave it alone.
@MainActor
private final class FakeLoginItem: LoginItemServing {
    var status: SMAppService.Status = .notRegistered
    var failure: Error?
    private(set) var calls: [String] = []

    func register() throws { try change("register", to: .enabled) }
    func unregister() throws { try change("unregister", to: .notRegistered) }

    private func change(_ call: String, to status: SMAppService.Status) throws {
        calls.append(call)
        if let failure { throw failure }
        self.status = status
    }
}
