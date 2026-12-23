import CryptoKit
import Foundation
import UpkeepPrivilegedHelperProtocol

enum ApplicationPackageInstallerError: LocalizedError {
    case insecureDownload
    case downloadFailed
    case checksumMismatch
    case invalidUpdateSignature
    case unsupportedPackage
    case missingApplication
    case bundleIdentifierMismatch
    case invalidSignature
    case teamIdentifierMismatch

    var errorDescription: String? {
        switch self {
        case .insecureDownload:
            return "更新包必须通过 HTTPS 下载。"
        case .downloadFailed:
            return "更新包下载失败。"
        case .checksumMismatch:
            return "更新包校验失败，已中止安装。"
        case .invalidUpdateSignature:
            return "Sparkle 更新包签名校验失败，已中止安装。"
        case .unsupportedPackage:
            return "不支持此更新包格式。"
        case .missingApplication:
            return "更新包中没有找到可安装的应用。"
        case .bundleIdentifierMismatch:
            return "更新包中的应用与当前安装的应用不一致。"
        case .invalidSignature:
            return "更新包的代码签名无效。"
        case .teamIdentifierMismatch:
            return "更新包的开发者签名与当前应用不一致。"
        }
    }
}

enum ApplicationPackageKind {
    case application
    case installerPackage
}

enum ApplicationPackageInstaller {
    static func install(
        from packageURL: URL,
        replacing application: AppRecord,
        expectedSHA512: String?,
        expectedSHA256: String? = nil,
        expectedEd25519Signature: String? = nil,
        ed25519PublicKey: String? = nil,
        allowsSparkleKeyRotation: Bool = false,
        requiresValidSignature: Bool = false,
        requiresTeamIdentifier: Bool = false,
        kind: ApplicationPackageKind = .application,
        expectedVersion: String? = nil,
        expectedBuildVersion: String? = nil,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) async throws {
        guard SecureUpdateURL.https(packageURL) != nil else {
            throw ApplicationPackageInstallerError.insecureDownload
        }

        let fileManager = FileManager.default
        let updateDirectory = try UpdateWorkingDirectory()
        defer { updateDirectory.remove() }
        let workingDirectory = updateDirectory.url

        progress(.indeterminate("正在下载…"))
        let downloadedURL = try await download(
            from: packageURL,
            into: workingDirectory,
            allowsInstallerPackage: kind == .installerPackage,
            progress: progress
        )

        if expectedSHA512 != nil || expectedSHA256 != nil
            || expectedEd25519Signature != nil || ed25519PublicKey != nil
        {
            progress(.indeterminate("正在校验…"))
            try verifyChecksums(
                of: downloadedURL,
                expectedSHA512: expectedSHA512,
                expectedSHA256: expectedSHA256
            )
        }
        if kind == .installerPackage {
            let package = try extractAndVerifyInstallerPackage(
                from: downloadedURL,
                into: workingDirectory.appendingPathComponent("extracted", isDirectory: true),
                signature: expectedEd25519Signature, publicKey: ed25519PublicKey)
            progress(.indeterminate("正在验证安装包…"))
            _ = try DeveloperPackageValidation.validate(
                packageURL: package, applicationURL: application.applicationURL,
                bundleIdentifier: application.bundleIdentifier,
                version: expectedVersion, buildVersion: expectedBuildVersion)
            try Task.checkCancellation()
            try await ApplicationProcess.quit(application)
            try PrivilegedPackageInstaller.installDeveloperPackage(
                packageURL: package, applicationURL: application.applicationURL,
                bundleIdentifier: application.bundleIdentifier,
                version: expectedVersion, buildVersion: expectedBuildVersion, progress: progress)
            return
        }
        progress(.indeterminate("正在解压…"))
        let signature = signatureRequirements(
            for: application.updateConfiguration,
            requiresValidSignature: requiresValidSignature,
            requiresTeamIdentifier: requiresTeamIdentifier,
            installedTeamIdentifier: {
                ApplicationCodeSigning.teamIdentifier(at: application.applicationURL)
            }
        )
        let extractedApplicationURL = try extractAndVerifyApplication(
            from: downloadedURL,
            into: workingDirectory.appendingPathComponent("extracted", isDirectory: true),
            matching: application,
            expectedEd25519Signature: expectedEd25519Signature,
            ed25519PublicKey: ed25519PublicKey,
            allowsSparkleKeyRotation: allowsSparkleKeyRotation,
            requiresValidSignature: signature.requiresValidSignature,
            requiresTeamIdentifier: signature.requiresTeamIdentifier
        )

        try await ApplicationProcess.quit(application)
        progress(.indeterminate("正在安装…"))
        _ = try fileManager.replaceItemAt(
            application.applicationURL,
            withItemAt: extractedApplicationURL,
            backupItemName: nil,
            options: .usingNewMetadataOnly
        )
        _ = try? await ProcessRunner.run(
            executableURL: URL(fileURLWithPath: "/usr/bin/xattr"),
            arguments: ["-dr", "com.apple.quarantine", application.applicationURL.path]
        )
    }

    /// Rules choose where a download comes from, never how far it is trusted.
    /// Whichever provider installs it, a rule-assigned source needs a valid code
    /// signature, and the installed developer's Team ID when the installed copy has one.
    static func signatureRequirements(
        for configuration: UpdateConfiguration,
        requiresValidSignature: Bool,
        requiresTeamIdentifier: Bool,
        installedTeamIdentifier: () -> String?
    ) -> (requiresValidSignature: Bool, requiresTeamIdentifier: Bool) {
        guard configuration.isRuleAssigned else {
            return (requiresValidSignature, requiresTeamIdentifier)
        }
        return (true, requiresTeamIdentifier || installedTeamIdentifier() != nil)
    }

    static func verifySHA512(of fileURL: URL, expected: String) throws {
        let data = try Data(contentsOf: fileURL)
        try verifySHA512(data, expected: expected)
    }

    static func extractAndVerifyApplication(
        from packageURL: URL,
        into directory: URL,
        matching application: AppRecord,
        expectedEd25519Signature: String? = nil,
        ed25519PublicKey: String? = nil,
        allowsSparkleKeyRotation: Bool = false,
        requiresValidSignature: Bool = false,
        requiresTeamIdentifier: Bool = false
    ) throws -> URL {
        var hasVerifiedUpdateSignature = false
        var needsKeyRotation = false
        if let expectedEd25519Signature, let ed25519PublicKey {
            do {
                try verifyEd25519Signature(
                    of: packageURL, signature: expectedEd25519Signature, publicKey: ed25519PublicKey
                )
                hasVerifiedUpdateSignature = true
            } catch ApplicationPackageInstallerError.invalidUpdateSignature
                where allowsSparkleKeyRotation
                && !ApplicationCodeSigning.sparkleRequiresVerificationBeforeExtraction(
                    at: application.applicationURL)
            {
                needsKeyRotation = true
            }
        } else if expectedEd25519Signature != nil || ed25519PublicKey != nil {
            throw ApplicationPackageInstallerError.invalidUpdateSignature
        }

        let candidateURL = try extractApplication(from: packageURL, into: directory)
        if needsKeyRotation, let expectedEd25519Signature, let ed25519PublicKey {
            try verifySparkleKeyRotation(
                of: packageURL, containing: candidateURL, replacing: application.applicationURL,
                signature: expectedEd25519Signature, previousPublicKey: ed25519PublicKey)
            hasVerifiedUpdateSignature = true
        }
        try verifyIdentity(
            of: candidateURL, matching: application,
            requiresValidSignature: requiresValidSignature,
            requiresTeamIdentifier: requiresTeamIdentifier,
            hasVerifiedUpdateSignature: hasVerifiedUpdateSignature)
        return candidateURL
    }

    static func verifySparkleKeyRotation(
        of packageURL: URL,
        containing candidateURL: URL,
        replacing installedURL: URL,
        signature: String,
        previousPublicKey: String,
        matchesDeveloperID: (URL, URL) -> Bool = ApplicationCodeSigning.matchesDeveloperID
    ) throws {
        // Sparkle permits key rotation only through the installed app's trusted code identity.
        // Never trust a key read from the download before that identity has been verified.
        guard !ApplicationCodeSigning.sparkleRequiresVerificationBeforeExtraction(at: installedURL),
            matchesDeveloperID(installedURL, candidateURL),
            let newPublicKey = ApplicationCodeSigning.sparklePublicEDKey(at: candidateURL),
            newPublicKey.filter({ !$0.isWhitespace })
                != previousPublicKey.filter({ !$0.isWhitespace })
        else { throw ApplicationPackageInstallerError.invalidUpdateSignature }
        try verifyEd25519Signature(of: packageURL, signature: signature, publicKey: newPublicKey)
    }

    static func verifySHA256(of fileURL: URL, expected: String) throws {
        let data = try Data(contentsOf: fileURL)
        try verifySHA256(data, expected: expected)
    }

    static func verifyEd25519Signature(
        of fileURL: URL,
        signature: String,
        publicKey: String
    ) throws {
        guard
            let signatureData = Data(base64Encoded: signature.filter { !$0.isWhitespace }),
            let publicKeyData = Data(base64Encoded: publicKey.filter { !$0.isWhitespace }),
            let verifier = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
        else {
            throw ApplicationPackageInstallerError.invalidUpdateSignature
        }

        let packageData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        guard verifier.isValidSignature(signatureData, for: packageData) else {
            throw ApplicationPackageInstallerError.invalidUpdateSignature
        }
    }

    private static func verifyChecksums(
        of fileURL: URL,
        expectedSHA512: String?,
        expectedSHA256: String?
    ) throws {
        let data = try Data(contentsOf: fileURL)
        if let expectedSHA512 {
            try verifySHA512(data, expected: expectedSHA512)
        }
        if let expectedSHA256 {
            try verifySHA256(data, expected: expectedSHA256)
        }
    }

    private static func verifySHA512(_ data: Data, expected: String) throws {
        let digest = Data(SHA512.hash(data: data))
        let normalizedExpected = expected.filter { !$0.isWhitespace }
        let encodedBytes = Array(normalizedExpected.utf8)
        let expectedDigest: Data?
        // Some electron-updater feeds (including TradingView) encode SHA-512 as
        // hex rather than Base64. Compare the decoded 64-byte digests in either case.
        if encodedBytes.count == 128,
            encodedBytes.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            })
        {
            expectedDigest = Data(
                stride(from: 0, to: encodedBytes.count, by: 2).compactMap { offset in
                    UInt8(
                        String(decoding: encodedBytes[offset..<offset + 2], as: UTF8.self),
                        radix: 16)
                })
        } else {
            expectedDigest = Data(base64Encoded: normalizedExpected)
        }
        guard let expectedDigest, expectedDigest.count == SHA512.byteCount,
            digest == expectedDigest
        else {
            throw ApplicationPackageInstallerError.checksumMismatch
        }
    }

    private static func verifySHA256(_ data: Data, expected: String) throws {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let normalizedExpected = expected.filter { !$0.isWhitespace }.lowercased()
        guard digest == normalizedExpected else {
            throw ApplicationPackageInstallerError.checksumMismatch
        }
    }

    static func architectureScore(of fileName: String, architecture: MacCPUArchitecture) -> Int {
        let name = fileName.lowercased()
        let isArm =
            name.contains("arm64") || name.contains("aarch64") || name.contains("apple-silicon")
        let isX64 =
            name.contains("x64") || name.contains("x86_64") || name.contains("amd64")
            || name.contains("intel")
        let isUniversal = name.contains("universal")

        switch architecture {
        case .arm64:
            if isArm && !isX64 { return 100 }
            if isUniversal { return 80 }
            if !isArm && !isX64 { return 40 }
            if isX64 { return 20 }
            return 0
        case .x64:
            if isX64 && !isArm { return 100 }
            if isUniversal { return 80 }
            if !isArm && !isX64 { return 40 }
            return 0
        }
    }

    static func packageKindScore(of fileName: String) -> Int {
        let name = fileName.lowercased()
        if name.hasSuffix(".blockmap") || name.hasSuffix(".exe") || name.hasSuffix(".msi")
            || name.hasSuffix(".deb") || name.hasSuffix(".rpm") || name.hasSuffix(".appimage")
        {
            return 0
        }
        if name.hasSuffix(".zip") { return 30 }
        if name.hasSuffix(".dmg") { return 20 }
        if isTarArchive(name) { return 10 }
        return 0
    }

    private static func isTarArchive(_ fileName: String) -> Bool {
        [".tar.gz", ".tgz", ".tar.xz"].contains(where: fileName.hasSuffix)
    }

    static func isPotentiallyInstallablePackageURL(_ url: URL) -> Bool {
        packageKindScore(of: url.lastPathComponent) > 0 || isGitHubReleaseAssetAPIURL(url)
    }

    static func isGitHubReleaseAssetAPIURL(_ url: URL) -> Bool {
        guard url.host?.lowercased() == "api.github.com" else {
            return false
        }
        let components = url.pathComponents.filter { $0 != "/" }
        guard components.count == 6,
            components[0].lowercased() == "repos",
            components[3].lowercased() == "releases",
            components[4].lowercased() == "assets"
        else {
            return false
        }
        return Int(components[5]) != nil
    }

    static func downloadRequest(for url: URL, githubToken: String? = nil) -> URLRequest {
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: 60
        )
        request.setValue("Upkeep", forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        if isGitHubReleaseAssetAPIURL(url) {
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        }
        GitHubRequestAuthorization.authorize(&request, token: githubToken)
        return request
    }

    static func downloadSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.waitsForConnectivity = true
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 30 * 60
        return configuration
    }

    /// Downloads into `directory`, the partial file included, so nothing outlives the
    /// update's own folder.
    static func download(
        from url: URL,
        into directory: URL,
        allowsInstallerPackage: Bool = false,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) async throws -> URL {
        let downloader = FileDownloadTask(
            destination: directory.appendingPathComponent("download.partial"),
            progress: progress
        )
        defer { downloader.invalidate() }

        let totalAttempts = NetworkRetryPolicy.downloadAttempts
        var failedAttempts = 0
        var furthestByteCount: Int64 = 0
        while true {
            do {
                let download = try await downloader.download(from: url)
                guard
                    let fileName = supportedPackageFileName(
                        suggestedFilename: download.suggestedFilename,
                        sourceURL: url,
                        allowsInstallerPackage: allowsInstallerPackage
                    )
                else {
                    try? FileManager.default.removeItem(at: download.url)
                    throw ApplicationPackageInstallerError.unsupportedPackage
                }
                let destinationURL = directory.appendingPathComponent(fileName)
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    try FileManager.default.removeItem(at: destinationURL)
                }
                try FileManager.default.moveItem(at: download.url, to: destinationURL)
                return destinationURL
            } catch let error as CancellationError {
                throw error
            } catch {
                guard NetworkRetryPolicy.shouldRetry(error) else {
                    throw NetworkRetryPolicy.presentableError(error, attempts: failedAttempts + 1)
                }
                // An attempt that got further continues from there without using up a retry,
                // so a server that keeps dropping the connection still delivers the whole file.
                let receivedByteCount = downloader.receivedByteCount
                if downloader.canResume,
                    receivedByteCount >= furthestByteCount + NetworkRetryPolicy.downloadProgressStep
                {
                    furthestByteCount = receivedByteCount
                    progress(.indeterminate("连接中断，正在继续下载…"))
                    try await NetworkRetryPolicy.sleepBeforeRetry(afterAttempt: 0)
                    continue
                }
                failedAttempts += 1
                guard failedAttempts < totalAttempts else {
                    throw NetworkRetryPolicy.presentableError(error, attempts: failedAttempts)
                }
                progress(
                    .indeterminate("连接中断，正在重试（\(failedAttempts + 1)/\(totalAttempts)）…"))
                try await NetworkRetryPolicy.sleepBeforeRetry(
                    afterAttempt: failedAttempts - 1,
                    retryAfter: NetworkRetryPolicy.retryAfterDelay(from: error)
                )
            }
        }
    }

    static func supportedPackageFileName(
        suggestedFilename: String?,
        sourceURL: URL,
        allowsInstallerPackage: Bool = false
    ) -> String? {
        for candidate in [suggestedFilename, sourceURL.lastPathComponent] {
            guard let candidate else { continue }
            let fileName = (candidate as NSString).lastPathComponent
            guard fileName != ".", fileName != "..",
                packageKindScore(of: fileName) > 0
                    || (allowsInstallerPackage && fileName.lowercased().hasSuffix(".pkg"))
            else {
                continue
            }
            return fileName
        }
        return nil
    }

    static func extractApplication(from packageURL: URL, into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileName = packageURL.lastPathComponent.lowercased()

        if fileName.hasSuffix(".zip") {
            try run("/usr/bin/ditto", ["-xk", packageURL.path, directory.path])
        } else if isTarArchive(fileName) {
            // System libarchive detects gzip and xz from the archive contents.
            try run("/usr/bin/tar", ["-xf", packageURL.path, "-C", directory.path])
        } else if fileName.hasSuffix(".dmg") {
            return try applicationFromDiskImage(packageURL, stagingDirectory: directory)
        } else {
            throw ApplicationPackageInstallerError.unsupportedPackage
        }

        guard let applicationURL = findApplication(in: directory) else {
            throw ApplicationPackageInstallerError.missingApplication
        }
        return applicationURL
    }

    private static func applicationFromDiskImage(
        _ diskImageURL: URL,
        stagingDirectory: URL
    ) throws -> URL {
        try withDiskImage(diskImageURL, stagingDirectory: stagingDirectory) { mountPoint in
            guard let application = findApplication(in: mountPoint) else {
                throw ApplicationPackageInstallerError.missingApplication
            }
            let staged = stagingDirectory.appendingPathComponent(application.lastPathComponent)
            try run("/usr/bin/ditto", [application.path, staged.path])
            return staged
        }
    }

    static func extractAndVerifyInstallerPackage(
        from archive: URL, into directory: URL, signature: String?, publicKey: String?
    ) throws -> URL {
        // Package installers cannot use Sparkle's app-bundle key rotation fallback.
        guard let signature, let publicKey else {
            throw ApplicationPackageInstallerError.invalidUpdateSignature
        }
        try verifyEd25519Signature(of: archive, signature: signature, publicKey: publicKey)
        return try extractInstallerPackage(from: archive, into: directory)
    }

    static func extractInstallerPackage(from archive: URL, into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if archive.pathExtension.lowercased() == "pkg" { return archive }
        if archive.pathExtension.lowercased() == "dmg" {
            return try withDiskImage(archive, stagingDirectory: directory) { mountPoint in
                let package = try installerPackage(in: mountPoint)
                let staged = directory.appendingPathComponent("update.pkg")
                try FileManager.default.copyItem(at: package, to: staged)
                return staged
            }
        }
        if archive.pathExtension.lowercased() == "zip" {
            try run("/usr/bin/ditto", ["-xk", archive.path, directory.path])
        } else if isTarArchive(archive.lastPathComponent.lowercased()) {
            try run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path])
        } else {
            throw ApplicationPackageInstallerError.unsupportedPackage
        }
        return try installerPackage(in: directory)
    }

    private static func installerPackage(in directory: URL) throws -> URL {
        let packages = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension.lowercased() == "pkg" }
        guard packages.count == 1, let package = packages.first,
            let values = try? package.resourceValues(forKeys: [
                .isRegularFileKey, .isSymbolicLinkKey,
            ]),
            values.isRegularFile == true, values.isSymbolicLink != true
        else { throw ApplicationPackageInstallerError.unsupportedPackage }
        return package
    }

    private static func withDiskImage(
        _ image: URL, stagingDirectory: URL, operation: (URL) throws -> URL
    ) throws -> URL {
        let mountPoint = stagingDirectory.appendingPathComponent("volume", isDirectory: true)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        try run(
            "/usr/bin/hdiutil",
            [
                "attach", image.path, "-nobrowse", "-readonly", "-noverify", "-mountpoint",
                mountPoint.path,
            ])
        defer { try? run("/usr/bin/hdiutil", ["detach", mountPoint.path, "-quiet", "-force"]) }
        return try operation(mountPoint)
    }

    private static func findApplication(in directory: URL) -> URL? {
        guard
            let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isPackageKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else {
            return nil
        }

        for case let itemURL as URL in enumerator {
            guard itemURL.pathExtension.lowercased() == "app" else {
                continue
            }
            let values = try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                continue
            }
            return itemURL
        }
        return nil
    }

    private static func verifyIdentity(
        of candidateURL: URL,
        matching application: AppRecord,
        requiresValidSignature: Bool,
        requiresTeamIdentifier: Bool,
        hasVerifiedUpdateSignature: Bool
    ) throws {
        guard let bundle = Bundle(url: candidateURL),
            let bundleIdentifier = bundle.bundleIdentifier,
            bundleIdentifier == application.bundleIdentifier
        else {
            throw ApplicationPackageInstallerError.bundleIdentifierMismatch
        }

        let installedTeam = ApplicationCodeSigning.teamIdentifier(at: application.applicationURL)
        let candidateTeam = ApplicationCodeSigning.teamIdentifier(at: candidateURL)
        if (requiresValidSignature || requiresTeamIdentifier)
            && !ApplicationCodeSigning.signatureIsValid(at: candidateURL)
        {
            throw ApplicationPackageInstallerError.invalidSignature
        }
        if !teamIdentifiersMatch(
            installed: installedTeam,
            candidate: candidateTeam,
            requiresTeamIdentifier: requiresTeamIdentifier,
            hasVerifiedUpdateSignature: hasVerifiedUpdateSignature
        ) {
            throw ApplicationPackageInstallerError.teamIdentifierMismatch
        }
    }

    static func teamIdentifiersMatch(
        installed: String?,
        candidate: String?,
        requiresTeamIdentifier: Bool,
        hasVerifiedUpdateSignature: Bool
    ) -> Bool {
        if let installed, let candidate {
            return installed == candidate
        }
        if requiresTeamIdentifier {
            return installed == nil && hasVerifiedUpdateSignature
        }
        return true
    }

    private static func run(_ executable: String, _ arguments: [String]) throws {
        try ProcessRunner.blockingRun(
            executableURL: URL(fileURLWithPath: executable),
            arguments: arguments
        )
    }
}

private struct DownloadedFile: Sendable {
    let url: URL
    let suggestedFilename: String?
}

/// Writes the download into a file of its own as it arrives. An interrupted attempt then
/// continues from the bytes already there with a range request, and the partial file
/// lives in the update's folder instead of URLSession's in the shared temporary folder.
private final class FileDownloadTask: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let destination: URL
    private let progress: @Sendable (UpdateProgress) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<DownloadedFile, any Error>?
    private var activeTask: URLSessionDataTask?
    private var isCancelled = false
    private var file: FileHandle?
    /// Why the download stopped its own task, such as a status code it refused.
    private var failure: (any Error)?
    private var isRequestingRange = false
    /// Bytes in the destination file, carried across attempts.
    private var receivedBytes: Int64 = 0
    private var expectedBytes: Int64?
    /// The ETag or Last-Modified date the bytes on disk came with. A range request made
    /// with it gets the rest of that same file, or the whole file again if it changed.
    private var validator: String?
    private var suggestedFilename: String?

    private lazy var session = URLSession(
        configuration: ApplicationPackageInstaller.downloadSessionConfiguration(),
        delegate: self,
        delegateQueue: nil
    )

    init(
        destination: URL,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) {
        self.destination = destination
        self.progress = progress
    }

    func download(from url: URL) async throws -> DownloadedFile {
        let token =
            GitHubRequestAuthorization.isAPIURL(url)
            ? await GitHubAccount.shared.authorizationToken() : nil
        let request = ApplicationPackageInstaller.downloadRequest(for: url, githubToken: token)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                start(request, continuation: continuation)
            }
        } onCancel: {
            cancel()
        }
    }

    /// Bytes on disk after the last attempt, including any carried over from earlier ones.
    var receivedByteCount: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return receivedBytes
    }

    var canResume: Bool {
        lock.lock()
        defer { lock.unlock() }
        return receivedBytes > 0 && validator != nil
    }

    func invalidate() {
        cancel()
        session.finishTasksAndInvalidate()
        lock.lock()
        let file = self.file
        self.file = nil
        lock.unlock()
        try? file?.close()
    }

    private func start(
        _ request: URLRequest,
        continuation: CheckedContinuation<DownloadedFile, any Error>
    ) {
        lock.lock()
        guard !isCancelled else {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }

        var request = request
        isRequestingRange = receivedBytes > 0 && validator != nil
        if isRequestingRange, let validator {
            request.setValue("bytes=\(receivedBytes)-", forHTTPHeaderField: "Range")
            request.setValue(validator, forHTTPHeaderField: "If-Range")
        }
        self.continuation = continuation
        failure = nil
        let task = session.dataTask(with: request)
        activeTask = task
        lock.unlock()
        task.resume()
    }

    private func cancel() {
        lock.lock()
        isCancelled = true
        let task = activeTask
        lock.unlock()
        task?.cancel()
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(GitHubRequestAuthorization.redirectedRequest(request))
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        do {
            guard let response = response as? HTTPURLResponse else {
                throw ApplicationPackageInstallerError.downloadFailed
            }
            if let refusal = refusal(of: response, from: dataTask) {
                throw refusal
            }
            try openFile(for: response)
            completionHandler(.allow)
        } catch {
            fail(error)
            completionHandler(.cancel)
        }
    }

    private func refusal(of response: HTTPURLResponse, from task: URLSessionTask) -> (any Error)? {
        if response.statusCode == 401,
            response.url.map(GitHubRequestAuthorization.isAPIURL) == true,
            let header = task.originalRequest?.value(forHTTPHeaderField: "Authorization"),
            header.hasPrefix("Bearer ")
        {
            let token = String(header.dropFirst(7))
            Task { @MainActor in GitHubAccount.shared.reject(token: token) }
            return GitHubAuthenticationError.invalidToken
        }
        guard (200..<300).contains(response.statusCode) else {
            return UpdateHTTPError.statusCode(
                response.statusCode,
                retryAfter: NetworkRetryPolicy.retryAfterDelay(from: response)
            )
        }
        return nil
    }

    private func openFile(for response: HTTPURLResponse) throws {
        lock.lock()
        defer { lock.unlock() }
        if response.statusCode == 206 {
            // The rest of the file on disk.
            guard isRequestingRange,
                let range = Self.contentRange(of: response), range.start == receivedBytes
            else {
                throw ApplicationPackageInstallerError.downloadFailed
            }
            let file = try FileHandle(forWritingTo: destination)
            try file.truncate(atOffset: UInt64(receivedBytes))
            self.file = file
            expectedBytes =
                range.total
                ?? (response.expectedContentLength > 0
                    ? receivedBytes + response.expectedContentLength : nil)
            suggestedFilename = suggestedFilename ?? response.suggestedFilename
            return
        }
        // The whole file, also when the server ignored the range or the file changed.
        try Data().write(to: destination)
        file = try FileHandle(forWritingTo: destination)
        receivedBytes = 0
        expectedBytes = response.expectedContentLength > 0 ? response.expectedContentLength : nil
        validator = Self.rangeValidator(of: response)
        suggestedFilename = response.suggestedFilename
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        lock.lock()
        guard let file else {
            lock.unlock()
            return
        }
        do {
            try file.write(contentsOf: data)
        } catch {
            failure = error
            lock.unlock()
            dataTask.cancel()
            return
        }
        receivedBytes += Int64(data.count)
        let completedBytes = receivedBytes
        let totalBytes = expectedBytes
        lock.unlock()

        guard let totalBytes, totalBytes > 0 else { return }
        progress(
            UpdateProgress(
                fractionCompleted: UpdateProgress.clamp(
                    Double(completedBytes) / Double(totalBytes)
                ),
                status: "正在下载…",
                completedBytes: completedBytes,
                totalBytes: totalBytes
            )
        )
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        lock.lock()
        let file = self.file
        self.file = nil
        let failure = self.failure
        self.failure = nil
        let isWhole = expectedBytes.map { receivedBytes == $0 } ?? true
        let suggestedFilename = self.suggestedFilename
        lock.unlock()
        try? file?.close()

        if let failure {
            finish(.failure(failure))
        } else if let error {
            if (error as? URLError)?.code == .cancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
        } else if file == nil {
            finish(.failure(ApplicationPackageInstallerError.downloadFailed))
        } else if !isWhole {
            // The connection closed before the body ended.
            finish(.failure(URLError(.networkConnectionLost)))
        } else {
            finish(.success(DownloadedFile(url: destination, suggestedFilename: suggestedFilename)))
        }
    }

    private func fail(_ error: any Error) {
        lock.lock()
        failure = error
        lock.unlock()
    }

    private func finish(_ result: Result<DownloadedFile, any Error>) {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return
        }
        self.continuation = nil
        activeTask = nil
        lock.unlock()
        continuation.resume(with: result)
    }

    /// Only a byte offset into the very file on disk can be resumed: not one a server
    /// compressed on the way, and not one without a validator that would tell it changed.
    private static func rangeValidator(of response: HTTPURLResponse) -> String? {
        if let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?.nonBlankValue,
            encoding.lowercased() != "identity"
        {
            return nil
        }
        if response.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased() == "none" {
            return nil
        }
        if let etag = response.value(forHTTPHeaderField: "ETag")?.nonBlankValue,
            !etag.hasPrefix("W/")
        {
            return etag
        }
        return response.value(forHTTPHeaderField: "Last-Modified")?.nonBlankValue
    }

    private static func contentRange(of response: HTTPURLResponse) -> (start: Int64, total: Int64?)?
    {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"),
            let match = value.wholeMatch(of: /\s*bytes\s+(\d+)-\d+\/(\d+|\*)\s*/),
            let start = Int64(match.1)
        else {
            return nil
        }
        return (start, Int64(match.2))
    }
}
