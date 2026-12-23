import AppKit
import Darwin
import Foundation
import LocalAuthentication
import UpkeepPrivilegedHelperProtocol

enum PrivilegedApplicationTrash {
    static func supports(_ url: URL) -> Bool {
        url.isFileURL && PrivilegedTrashPolicy.isSupportedApplicationPath(url.path)
            && url.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL
    }

    static func moveToTrash(
        _ urls: [URL],
        prepare: @Sendable () async throws -> Bool = prepareHelper,
        authenticate: @Sendable ([URL]) async throws -> Void = authenticateUser,
        move: @Sendable ([URL]) async throws -> Void = moveUsingHelper
    ) async throws -> Bool {
        guard !urls.isEmpty, urls.allSatisfy(supports) else { return false }
        try Task.checkCancellation()
        // Check actual helper availability before asking for Touch ID. Once the user
        // authenticates, failures must be reported, never followed by a Finder prompt.
        guard try await prepare() else { return false }
        try Task.checkCancellation()
        try await authenticate(urls)
        try Task.checkCancellation()
        try await move(urls)
        return true
    }

    private static func prepareHelper() async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            guard PrivilegedTrashPolicy.isAdministrator(geteuid()) else { return false }
            guard PrivilegedHelperConnection.isBundled else { return false }
            return try PrivilegedHelperConnection.withConnection { helper in
                try helper.request(timeout: 15, timeoutError: .unreachable) { proxy, reply in
                    proxy.canTrashApplications(withReply: reply)
                }
            }
        }.value
    }

    @MainActor
    private static func authenticateUser(_ urls: [URL]) async throws {
        let context = LAContext()
        defer { context.invalidate() }
        context.localizedCancelTitle = "取消卸载"
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw error ?? failure("系统身份验证暂不可用，请稍后重试。")
        }
        let names = urls.prefix(3).map { $0.deletingPathExtension().lastPathComponent }
            .joined(separator: "、")
        NSApp.activate(ignoringOtherApps: true)
        do {
            let authenticated = try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "将“\(names)”移到废纸篓"
            )
            guard authenticated else { throw FinderTrashError.authorizationCancelled }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel:
                throw FinderTrashError.authorizationCancelled
            default: throw error
            }
        }
    }

    private static func moveUsingHelper(_ urls: [URL]) async throws {
        try await Task.detached(priority: .userInitiated) {
            try prepareTrashDirectory()
            try request { proxy, reply in
                proxy.trashApplications(paths: urls.map(\.path), withReply: reply)
            }
        }.value
    }

    /// Asks the helper to stop the system daemons of an application in /Applications.
    /// Returns false when the helper is not available to this account.
    static func stopLaunchDaemons(of applicationURL: URL) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            guard PrivilegedTrashPolicy.isAdministrator(geteuid()) else { return false }
            guard PrivilegedHelperConnection.isBundled else { return false }
            try request { proxy, reply in
                proxy.stopLaunchDaemons(applicationPath: applicationURL.path, withReply: reply)
            }
            return true
        }.value
    }

    static func prepareTrashDirectory(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let trash = homeDirectory.appendingPathComponent(".Trash", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: trash, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            // An existing Trash is the normal case. Do not replace it or alter its
            // permissions. lstat also rejects symlinks, including dangling ones.
            var info = stat()
            guard lstat(trash.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                throw error
            }
        }
    }

    private static func request(
        _ send: (UpkeepPrivilegedHelperProtocol, @escaping @Sendable (String?) -> Void) -> Void
    ) throws {
        try PrivilegedHelperConnection.withConnection { helper in
            if let message = try helper.request(
                timeout: 15, timeoutError: .failed("卸载助手未及时返回结果，请检查应用是否仍在原位置。"), send)
            {
                throw failure(message)
            }
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(
            domain: "Upkeep.PrivilegedTrash", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
    }
}
