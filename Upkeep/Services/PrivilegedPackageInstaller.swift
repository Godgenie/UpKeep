import AppKit
import LocalAuthentication
import UpkeepPrivilegedHelperProtocol

enum PrivilegedPackageInstaller {
    private static let installTimeout = PrivilegedHelperError.failed(
        "安装助手未及时返回结果，安装结果尚未确认。请检查应用版本后再试。")

    static func installAppStorePackage(
        packageURL: URL, receiptURL: URL, applicationURL: URL,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) throws {
        let name = FileManager.default.displayName(atPath: applicationURL.path)
        try withAppStoreAuthorization(reason: "为“\(name)”安装更新", progress: progress) { helper in
            progress(.indeterminate("正在安装…"))
            let message: String? = try helper.request(timeout: 300, timeoutError: installTimeout) {
                proxy, reply in
                proxy.installAppStorePackage(
                    packagePath: packageURL.path, receiptPath: receiptURL.path,
                    applicationPath: applicationURL.path, withReply: reply)
            }
            if let message, !message.isEmpty { throw PrivilegedHelperError.failed(message) }
        }
    }

    static func checkAppStoreAuthorization() throws {
        try withAppStoreAuthorization(reason: "测试 App Store 安装授权，不会安装应用") { _ in }
    }

    private static func withAppStoreAuthorization(
        reason: String, progress: @escaping @Sendable (UpdateProgress) -> Void = { _ in },
        perform operation: (PrivilegedHelperConnection) throws -> Void
    ) throws {
        guard PrivilegedTrashPolicy.isAdministrator(geteuid()) else {
            throw PrivilegedHelperError.failed("当前账户没有安装系统更新所需的管理员权限。")
        }
        try PrivilegedHelperConnection.withConnection { helper in
            progress(.indeterminate("正在等待触控 ID 授权…"))
            try authenticate(reason: reason)
            try operation(helper)
        }
    }

    // The signed helper provides the privilege. Touch ID confirms just this request.
    // Never reuse an unlock, offer a password, or silently retry a rejected operation.
    static func authenticate(
        reason: String, context: LAContext = LAContext(), timeout: TimeInterval = 120
    ) throws {
        defer { context.invalidate() }
        let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
        context.localizedFallbackTitle = ""
        context.localizedCancelTitle = "取消"
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(policy, error: &error), context.biometryType == .touchID
        else { throw authenticationError(error) }

        let result = PrivilegedHelperReply<Result<Void, Error>>()
        DispatchQueue.main.async { NSApp?.activate(ignoringOtherApps: true) }
        context.evaluatePolicy(policy, localizedReason: reason) { success, error in
            result.resolve(success ? .success(()) : .failure(authenticationError(error)))
        }
        try result.wait(
            timeout: timeout,
            otherwise: .failure(PrivilegedHelperError.failed("触控 ID 授权超时，请重试。"))
        ).get()
    }

    private static func authenticationError(_ error: Error?) -> PrivilegedHelperError {
        switch (error as? LAError)?.code {
        case .userCancel, .appCancel, .systemCancel, .userFallback:
            .failed("已取消触控 ID 授权。")
        case .biometryLockout:
            .failed("触控 ID 已锁定，请先解锁 Mac 后重试。")
        case .biometryNotEnrolled:
            .failed("尚未录入指纹。请在系统设置的“触控 ID 与密码”中添加指纹，或在 App Store 中更新。")
        case .authenticationFailed:
            .failed("指纹验证失败，请重试。")
        default:
            .failed("触控 ID 暂不可用，请稍后重试，或在 App Store 中更新。")
        }
    }

    static func installDeveloperPackage(
        packageURL: URL, applicationURL: URL, bundleIdentifier: String,
        version: String?, buildVersion: String?,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) throws {
        try PrivilegedHelperConnection.withConnection { helper in
            progress(.indeterminate("正在安装…"))
            let message: String? = try helper.request(timeout: 1500, timeoutError: installTimeout) {
                proxy, reply in
                proxy.installDeveloperPackage(
                    packagePath: packageURL.path, applicationPath: applicationURL.path,
                    bundleIdentifier: bundleIdentifier, version: version,
                    buildVersion: buildVersion,
                    withReply: reply)
            }
            if let message, !message.isEmpty { throw PrivilegedHelperError.failed(message) }
        }
    }
}
