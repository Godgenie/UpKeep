import Foundation
import LocalAuthentication
import Security
import ServiceManagement
import UpkeepPrivilegedHelperProtocol
import XCTest

@testable import Upkeep

final class PrivilegedPackageInstallerTests: XCTestCase {
    func testLocalXPCRequirementRejectsAnotherBinaryWithSameIdentifier() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let peers = try ["true", "false"].map { name in
            let binary = folder.appendingPathComponent(name)
            try FileManager.default.copyItem(
                at: URL(fileURLWithPath: "/usr/bin/" + name), to: binary)
            _ = try ProcessRunner.blockingRun(
                executableURL: URL(fileURLWithPath: "/usr/bin/codesign"),
                arguments: [
                    "--force", "--sign", "-", "--identifier", "test.peer",
                    "--requirements", "=designated => identifier \"test.peer\"", binary.path,
                ])
            return binary
        }
        XCTAssertEqual(
            CodeSignature.designatedRequirement(at: peers[0]),
            CodeSignature.designatedRequirement(at: peers[1]))
        let expression = try XCTUnwrap(CodeSignature.xpcRequirement(at: peers[0]))
        var requirement: SecRequirement?
        XCTAssertEqual(
            SecRequirementCreateWithString(expression as CFString, [], &requirement), errSecSuccess)
        let rule = try XCTUnwrap(requirement)
        for (index, binary) in peers.enumerated() {
            var code: SecStaticCode?
            XCTAssertEqual(SecStaticCodeCreateWithPath(binary as CFURL, [], &code), errSecSuccess)
            let status = SecStaticCodeCheckValidity(try XCTUnwrap(code), [], rule)
            XCTAssertEqual(status == errSecSuccess, index == 0)
        }
    }

    func testLateReplyCannotReplaceTimeout() {
        let reply = PrivilegedHelperReply<Bool>()
        XCTAssertFalse(reply.wait(timeout: 0, otherwise: false))
        reply.resolve(true)
        XCTAssertFalse(reply.wait(timeout: 0, otherwise: true))
    }

    func testDuplicateReplyCannotReplaceOriginalResult() {
        let reply = PrivilegedHelperReply<Bool>()
        reply.resolve(true)
        reply.resolve(false)
        XCTAssertTrue(reply.wait(timeout: 0, otherwise: false))
    }
    func testEnabledServiceUsesOneConnectionWithoutRefreshingRegistration() throws {
        let service = TestService(.enabled)
        XCTAssertEqual(try service.connect(), 1)
        XCTAssertEqual(service.events, ["ping"])
    }

    func testNewRegistrationWaitsForApprovalWithoutConnecting() {
        let service = TestService(.notRegistered)
        service.afterRegistration = .requiresApproval
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .approvalRequired)
        }
        XCTAssertEqual(service.events, ["register"])
    }

    func testDeniedRegistrationStillOffersLoginItemsWhenStatusIsNotRegistered() {
        for error in [
            NSError(domain: SMAppServiceErrorDomain, code: Int(EPERM)),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM)),
            NSError(domain: SMAppServiceErrorDomain, code: Int(kSMErrorLaunchDeniedByUser)),
        ] {
            let service = TestService(.notRegistered)
            service.registerError = error
            XCTAssertThrowsError(try service.connect()) {
                XCTAssertEqual($0 as? PrivilegedHelperError, .approvalRequired)
            }
            XCTAssertEqual(service.events, ["register"])
        }
    }

    func testRegistrationSignatureFailureIsNotReportedAsMissingApproval() {
        let service = TestService(.notRegistered)
        service.registerError = NSError(
            domain: SMAppServiceErrorDomain, code: Int(kSMErrorInvalidSignature))
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual(($0 as NSError).code, Int(kSMErrorInvalidSignature))
        }
        XCTAssertEqual(service.events, ["register"])
    }

    func testDisabledServiceIsNeverSilentlyReRegistered() {
        let service = TestService(.requiresApproval)
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .approvalRequired)
        }
        XCTAssertTrue(service.events.isEmpty)
    }

    func testExplicitRepairReplacesPendingRegistrationAndRespectsSystemDecision() {
        let service = TestService(.requiresApproval)
        service.afterRegistration = .requiresApproval
        XCTAssertThrowsError(try service.connect(repair: true)) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .approvalRequired)
        }
        XCTAssertEqual(service.events, ["unregister", "register"])
    }

    func testMissingServiceIsNotRegistered() {
        let service = TestService(.notFound)
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .missing)
        }
        XCTAssertTrue(service.events.isEmpty)
    }

    func testFailedHandshakeDoesNotDisableTheServiceOrRetryRegistration() throws {
        let service = TestService(.enabled)
        service.failures = 1
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .unreachable)
        }
        XCTAssertEqual(service.events, ["ping"])
        XCTAssertEqual(try service.connect(), 2)
        XCTAssertEqual(service.events, ["ping", "ping"])
    }

    func testFailedRepairDoesNotLoop() {
        let service = TestService(.enabled)
        service.failures = 1
        XCTAssertThrowsError(try service.connect(repair: true))
        XCTAssertEqual(service.events, ["unregister", "register", "ping"])
    }

    func testApprovalRevokedDuringHandshakePreventsRepair() {
        let service = TestService(.enabled)
        service.revokeOnPing = true
        XCTAssertThrowsError(try service.connect()) {
            XCTAssertEqual($0 as? PrivilegedHelperError, .approvalRequired)
        }
        XCTAssertEqual(service.events, ["ping"])
    }

    func testUnregisterTimeoutPreventsRegistration() {
        let service = TestService(.enabled)
        service.unregisterError = .unregisterTimeout
        XCTAssertThrowsError(try service.connect(repair: true))
        XCTAssertEqual(service.events, ["unregister"])
    }

    func testInstallRequiresFreshTouchIDAndHidesPasswordFallback() throws {
        let context = TestContext()
        try PrivilegedPackageInstaller.authenticate(reason: "安装测试", context: context)
        XCTAssertEqual(
            context.policies,
            [
                .deviceOwnerAuthenticationWithBiometrics, .deviceOwnerAuthenticationWithBiometrics,
            ])
        XCTAssertEqual(context.localizedFallbackTitle, "")
        XCTAssertEqual(context.touchIDAuthenticationAllowableReuseDuration, 0)
        XCTAssertEqual(context.reason, "安装测试")
        XCTAssertTrue(context.invalidated)
    }

    func testMissingOrLockedBiometricsNeverRequestPassword() {
        for code in [LAError.Code.biometryNotAvailable, .biometryLockout, .biometryNotEnrolled] {
            let context = TestContext()
            context.unavailable = code
            XCTAssertThrowsError(
                try PrivilegedPackageInstaller.authenticate(reason: "测试", context: context))
            XCTAssertEqual(context.policies, [.deviceOwnerAuthenticationWithBiometrics])
            XCTAssertTrue(context.invalidated)
        }
    }

    func testRejectedAuthenticationIsTerminal() {
        for code in [
            LAError.Code.userCancel, .appCancel, .userFallback, .authenticationFailed,
            .systemCancel,
        ] {
            let context = TestContext()
            context.rejection = code
            XCTAssertThrowsError(
                try PrivilegedPackageInstaller.authenticate(reason: "测试", context: context))
            XCTAssertEqual(
                context.policies,
                Array(repeating: .deviceOwnerAuthenticationWithBiometrics, count: 2))
            XCTAssertTrue(context.invalidated)
        }
    }

    func testAuthenticationTimeoutInvalidatesContext() {
        let context = TestContext()
        context.skipReply = true
        XCTAssertThrowsError(
            try PrivilegedPackageInstaller.authenticate(reason: "测试", context: context, timeout: 0))
        XCTAssertTrue(context.invalidated)
    }
}

private final class TestService {
    var status: SMAppService.Status
    var events: [String] = []
    var afterRegistration: SMAppService.Status = .enabled
    var failures = 0
    var revokeOnPing = false
    var registerError: NSError?
    var unregisterError: PrivilegedHelperError?
    var connections = 0

    init(_ status: SMAppService.Status) { self.status = status }

    func connect(repair: Bool = false) throws -> Int {
        try PrivilegedHelperConnection.connect(
            repair: repair, status: { status },
            unregister: {
                events.append("unregister")
                if let unregisterError { throw unregisterError }
                status = .notRegistered
            },
            register: {
                events.append("register")
                if let registerError { throw registerError }
                status = afterRegistration
            },
            handshake: {
                connections += 1
                events.append("ping")
                if revokeOnPing { status = .requiresApproval }
                guard !revokeOnPing, connections > failures else {
                    throw PrivilegedHelperError.unreachable
                }
                return connections
            })
    }
}

private final class TestContext: LAContext, @unchecked Sendable {
    var unavailable: LAError.Code?
    var rejection: LAError.Code?
    var skipReply = false
    var invalidated = false
    var policies: [LAPolicy] = []
    var reason: String?

    override var biometryType: LABiometryType { .touchID }

    override func canEvaluatePolicy(_ policy: LAPolicy, error: NSErrorPointer) -> Bool {
        policies.append(policy)
        if let unavailable { error?.pointee = LAError(unavailable) as NSError }
        return unavailable == nil
    }

    override func evaluatePolicy(
        _ policy: LAPolicy, localizedReason: String,
        reply: @escaping @Sendable (Bool, Error?) -> Void
    ) {
        policies.append(policy)
        reason = localizedReason
        if !skipReply { reply(rejection == nil, rejection.map { LAError($0) }) }
    }

    override func invalidate() { invalidated = true }
}
