import Foundation
import OSLog
import ServiceManagement
import UpkeepPrivilegedHelperProtocol

enum PrivilegedHelperError: LocalizedError, Equatable {
    case missing, invalidSignature, approvalRequired, unreachable, unregisterTimeout
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .missing: "当前版本未包含安装助手，请使用完整的 Upkeep 应用。"
        case .invalidSignature: "无法验证 Upkeep 或安装助手的签名，请重新安装完整的应用。"
        case .approvalRequired: "请在“系统设置 → 通用 → 登录项”中允许 Upkeep 后台活动，再重试。"
        case .unreachable: "安装助手未响应。请在 Upkeep 设置中重新注册助手，再重试。"
        case .unregisterTimeout: "系统尚未完成注销安装助手，请稍后重试。"
        case .failed(let message): message
        }
    }
}

struct PrivilegedHelperConnection {
    private static let logger = Logger(
        subsystem: "com.chengzhong.Upkeep", category: "PrivilegedInstaller")
    // Registration can terminate the daemon. Serialize it with all privileged operations.
    private static let operationLock = NSLock()
    private let connection: NSXPCConnection

    static var isBundled: Bool {
        let plist = UpkeepPrivilegedHelperConstants.launchDaemonPlistName
        return FileManager.default.fileExists(
            atPath: Bundle.main.bundleURL.appendingPathComponent(
                "Contents/Library/LaunchDaemons/\(plist)"
            ).path)
    }

    static func prepareIfBundled() {
        guard isBundled else { return }
        do {
            try withConnection { _ in logger.notice("安装助手已连接") }
        } catch {
            logger.error("安装助手未就绪：\(error.localizedDescription, privacy: .public)")
        }
    }

    /// Called off the main thread. Only an explicit repair in Settings may reset a pending registration.
    static func withConnection<Value>(
        repair: Bool = false, _ operation: (Self) throws -> Value
    ) throws -> Value {
        try operationLock.withLock {
            guard isBundled else { throw PrivilegedHelperError.missing }
            guard ApplicationCodeSigning.signatureIsValid(at: Bundle.main.bundleURL),
                let executable = Bundle.main.executableURL,
                let requirement = CodeSignature.xpcRequirement(
                    at: executable.deletingLastPathComponent().appendingPathComponent(
                        "UpkeepPrivilegedHelper"))
            else { throw PrivilegedHelperError.invalidSignature }

            let service = SMAppService.daemon(
                plistName: UpkeepPrivilegedHelperConstants.launchDaemonPlistName)
            let helper = try connect(
                repair: repair, status: { service.status },
                unregister: {
                    let result = PrivilegedHelperReply<Error?>()
                    service.unregister { result.resolve($0) }
                    if let error = result.wait(
                        timeout: 15, otherwise: PrivilegedHelperError.unregisterTimeout)
                    {
                        throw error
                    }
                },
                register: { try service.register() },
                handshake: { try open(requirement: requirement) })
            defer { helper.connection.invalidate() }
            return try operation(helper)
        }
    }

    static func connect<Connection>(
        repair: Bool, status: () -> SMAppService.Status,
        unregister: () throws -> Void, register: () throws -> Void,
        handshake: () throws -> Connection
    ) throws -> Connection {
        switch status() {
        case .enabled where !repair:
            // A failed handshake is not permission to unregister a working daemon.
            // macOS can leave it disabled even if the Login Items switch stays on.
            do { return try handshake() } catch {
                if status() == .requiresApproval { throw PrivilegedHelperError.approvalRequired }
                throw error
            }
        case .enabled:
            try unregister()
        case .requiresApproval:
            guard repair else { throw PrivilegedHelperError.approvalRequired }
            try unregister()
        case .notRegistered: break
        case .notFound: throw PrivilegedHelperError.missing
        @unknown default: throw PrivilegedHelperError.unreachable
        }
        do {
            try register()
        } catch let error as NSError {
            // macOS can report EPERM with .notRegistered after removing a broken
            // daemon, even though its approval switch is still in Login Items.
            logger.error("注册助手失败：\(error.domain, privacy: .public) \(error.code)")
            if status() == .requiresApproval
                || ((error.domain == SMAppServiceErrorDomain || error.domain == NSPOSIXErrorDomain)
                    && error.code == Int(EPERM))
                || (error.domain == SMAppServiceErrorDomain
                    && error.code == kSMErrorLaunchDeniedByUser)
            {
                throw PrivilegedHelperError.approvalRequired
            }
            throw error
        }
        switch status() {
        case .enabled: return try handshake()
        case .requiresApproval: throw PrivilegedHelperError.approvalRequired
        default: throw PrivilegedHelperError.unreachable
        }
    }

    private static func open(requirement: String) throws -> Self {
        let connection = NSXPCConnection(
            machServiceName: UpkeepPrivilegedHelperConstants.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: UpkeepPrivilegedHelperProtocol.self)
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        let helper = Self(connection: connection)
        do {
            try helper.request(timeout: 5, timeoutError: .unreachable) { proxy, reply in
                proxy.ping { reply(()) }
            }
            return helper
        } catch {
            connection.invalidate()
            logger.error("安装助手连接失败：\(error.localizedDescription, privacy: .public)")
            throw PrivilegedHelperError.unreachable
        }
    }

    func request<Value: Sendable>(
        timeout: TimeInterval, timeoutError: PrivilegedHelperError,
        _ send: (UpkeepPrivilegedHelperProtocol, @escaping @Sendable (Value) -> Void) -> Void
    ) throws -> Value {
        let result = PrivilegedHelperReply<Result<Value, Error>>()
        guard
            let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                result.resolve(.failure(error))
            }) as? UpkeepPrivilegedHelperProtocol
        else { throw PrivilegedHelperError.unreachable }
        send(proxy) { result.resolve(.success($0)) }
        return try result.wait(timeout: timeout, otherwise: .failure(timeoutError)).get()
    }
}

// XPC may report an error or a reply after the caller has timed out. Only the
// first terminal result is accepted, including when that result is a timeout.
final class PrivilegedHelperReply<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Value?

    func resolve(_ result: Value) {
        lock.withLock {
            guard value == nil else { return }
            value = result
            semaphore.signal()
        }
    }

    func wait(timeout: TimeInterval, otherwise fallback: Value) -> Value {
        _ = semaphore.wait(timeout: .now() + timeout)
        return lock.withLock {
            if let value { return value }
            value = fallback
            return fallback
        }
    }
}
