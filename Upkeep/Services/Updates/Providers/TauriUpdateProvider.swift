import Foundation

struct TauriUpdateManifest: Equatable, Sendable {
    struct Platform: Equatable, Sendable {
        let url: URL
        let sha256: String?
        let sha512: String?
        let size: Int64?
    }

    var version: String
    var notes: String?
    var publicationDate: Date?
    var releaseNotesURL: URL?
    var downloadPageURL: URL?
    var platforms: [String: Platform]
    /// The one package a dynamic update server answers with, chosen for the target in
    /// the request instead of listed by platform.
    var package: Platform? = nil

    func homepageURL(
        endpoint: URL? = nil,
        architecture: MacCPUArchitecture = .current
    ) -> URL? {
        TauriHomepage.url(
            downloadPage: downloadPageURL,
            releaseNotesURL: releaseNotesURL,
            packageURL: selectedPlatform(architecture: architecture)?.url,
            endpoint: endpoint
        )
    }

    func selectedPlatform(architecture: MacCPUArchitecture = .current) -> Platform? {
        // Tauri's Mac updater installs only an app archive, so this URL needn't name
        // one: CrabNebula's carries the file name in its Content-Disposition.
        if let package {
            return package
        }
        let preferredKeys: [String]
        switch architecture {
        case .arm64:
            preferredKeys = [
                "darwin-aarch64",
                "darwin-aarch64-app",
                "darwin-arm64",
                "aarch64-apple-darwin",
                "darwin-universal",
                "universal-apple-darwin",
                "darwin-x86_64",
                "darwin-x86_64-app",
                "darwin-amd64",
                "x86_64-apple-darwin",
            ]
        case .x64:
            preferredKeys = [
                "darwin-x86_64",
                "darwin-x86_64-app",
                "darwin-amd64",
                "x86_64-apple-darwin",
                "darwin-universal",
                "universal-apple-darwin",
            ]
        }

        for key in preferredKeys {
            if let platform = platforms[key], Self.isInstallable(platform.url) {
                return platform
            }
        }

        // A Darwin target alone does not establish CPU compatibility.
        return nil
    }

    static func parse(_ data: Data) -> TauriUpdateManifest? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let version = (json["version"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines),
            !version.isEmpty
        else {
            return nil
        }

        var platforms: [String: Platform] = [:]
        let package: Platform?
        if let rawPlatforms = json["platforms"] as? [String: Any] {
            for (key, value) in rawPlatforms {
                if let dictionary = value as? [String: Any],
                    let platform = Self.platform(in: dictionary)
                {
                    platforms[key] = platform
                }
            }
            package = nil
        } else {
            // A dynamic update server describes one package at the top level.
            package = Self.platform(in: json)
        }

        guard !platforms.isEmpty || package != nil else {
            return nil
        }

        return TauriUpdateManifest(
            version: version.hasPrefix("v") || version.hasPrefix("V")
                ? String(version.dropFirst())
                : version,
            notes: {
                let notes = (json["notes"] as? String)?.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                return notes?.isEmpty == true ? nil : notes
            }(),
            publicationDate: (json["pub_date"] as? String).flatMap(parseDate),
            releaseNotesURL: (json["release_notes_url"] as? String).flatMap(
                SecureUpdateURL.https(string:)
            ),
            downloadPageURL: (json["download_page"] as? String).flatMap(
                SecureUpdateURL.https(string:)),
            platforms: platforms,
            package: package
        )
    }

    private static func platform(in dictionary: [String: Any]) -> Platform? {
        guard let urlString = dictionary["url"] as? String,
            let url = SecureUpdateURL.https(string: urlString)
        else {
            return nil
        }
        return Platform(
            url: url,
            sha256: (dictionary["sha256"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines),
            sha512: (dictionary["sha512"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines),
            size: JSONByteCount.parse(dictionary["size"])
        )
    }

    private static func isInstallable(_ url: URL) -> Bool {
        ApplicationPackageInstaller.isPotentiallyInstallablePackageURL(url)
    }

    private static func parseDate(_ value: String) -> Date? {
        ISO8601Parsing.date(from: value)
    }
}

struct TauriUpdateProvider: Sendable {
    var fetchData: @Sendable (URL) async throws -> Data?
    /// The update endpoint's answer with its status: a dynamic update server answers
    /// 204 when the version in the request is current.
    var fetchResponse: @Sendable (URL) async throws -> (statusCode: Int, data: Data)?

    init() {
        fetchData = { try await UpdateHTTP.successfulData(from: $0) }
        fetchResponse = { try await UpdateHTTP.response(from: $0) }
    }

    init(fetchData: @escaping @Sendable (URL) async throws -> Data?) {
        self.fetchData = fetchData
        fetchResponse = { url in try await fetchData(url).map { (200, $0) } }
    }

    init(fetchResponse: @escaping @Sendable (URL) async throws -> (statusCode: Int, data: Data)?) {
        self.fetchResponse = fetchResponse
        fetchData = { url in
            guard let response = try await fetchResponse(url),
                (200..<300).contains(response.statusCode), response.statusCode != 204
            else { return nil }
            return response.data
        }
    }

    func check(_ application: AppRecord, fallbackNotes: AppRecord? = nil) async -> AppRecord {
        var application = application

        guard let endpoint = application.updateConfiguration.feedURL,
            SecureUpdateURL.https(endpoint) != nil
        else {
            application.status = .selfManaged
            return application
        }

        do {
            guard
                let manifest = try await fetchManifest(
                    from: endpoint, includesPrereleases: application.acceptsPrereleases)
            else {
                application.applyInstalledRelease()
                return application
            }
            let selectedPlatform = manifest.selectedPlatform()
            let releaseNotes: String?
            var notesURL = manifest.releaseNotesURL
            if let notes = manifest.notes?.nonBlankValue {
                releaseNotes = notes
            } else if let fallbackNotes,
                fallbackNotes.latestVersion?.split(separator: ",").first.map(String.init)
                    == manifest.version,
                let notes = fallbackNotes.releaseNotes?.nonBlankValue
            {
                releaseNotes = notes
                notesURL = fallbackNotes.releaseNotesURL
            } else if let releaseNotesURL = manifest.releaseNotesURL {
                releaseNotes = await ReleaseNotesFetcher.fetch(
                    from: releaseNotesURL,
                    packageURL: selectedPlatform?.url,
                    fetchData: fetchData
                )
            } else {
                releaseNotes = await ReleaseNotesFetcher.fetch(
                    from: nil, packageURL: selectedPlatform?.url, fetchData: fetchData
                )
            }
            if let homepageURL = manifest.homepageURL(endpoint: endpoint) {
                application.updateConfiguration.homepageURL = homepageURL
            }
            application.applyRemoteRelease(
                version: manifest.version,
                releaseDate: manifest.publicationDate,
                releaseNotes: releaseNotes,
                releaseNotesURL: notesURL,
                packageURL: selectedPlatform?.url,
                packageByteCount: selectedPlatform?.size,
                canInstall: selectedPlatform != nil
            )
        } catch is CancellationError {
            return application
        } catch {
            application.status = .unavailable("Tauri Updater 更新源暂时无法访问。")
        }

        return application
    }

    func upgrade(
        _ application: AppRecord,
        progress: @escaping @Sendable (UpdateProgress) -> Void
    ) async throws {
        guard let endpoint = application.updateConfiguration.feedURL,
            SecureUpdateURL.https(endpoint) != nil
        else {
            throw ProcessRunnerError.failed(status: 1, message: "此应用没有安全的 Tauri Updater 更新源。")
        }

        progress(.indeterminate("正在检查更新…"))
        guard
            let manifest = try await fetchManifest(
                from: endpoint, includesPrereleases: application.acceptsPrereleases)
        else {
            throw ProcessRunnerError.failed(status: 1, message: "更新源显示已是最新版本。")
        }
        guard let platform = manifest.selectedPlatform() else {
            throw ProcessRunnerError.failed(status: 1, message: "更新源中没有兼容此 Mac 的安装包。")
        }

        try await ApplicationPackageInstaller.install(
            from: platform.url,
            replacing: application,
            expectedSHA512: platform.sha512,
            expectedSHA256: platform.sha256,
            progress: progress
        )
    }

    /// Nil when a dynamic update server has nothing newer than the installed version.
    private func fetchManifest(from url: URL, includesPrereleases: Bool) async throws
        -> TauriUpdateManifest?
    {
        guard let response = try await fetchResponse(url) else {
            throw ProcessRunnerError.failed(status: 1, message: "无法读取 Tauri Updater 更新清单。")
        }
        if response.statusCode == 204 {
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            throw ProcessRunnerError.failed(status: 1, message: "无法读取 Tauri Updater 更新清单。")
        }
        let data = response.data
        if let manifest = TauriUpdateManifest.parse(data) {
            return manifest
        }

        guard
            let catalogURL = TauriUpdateCatalog.parse(data)?.latestManifestURL(
                includesPrereleases: includesPrereleases),
            catalogURL != url,
            let catalogData = try await fetchData(catalogURL),
            let manifest = TauriUpdateManifest.parse(catalogData)
        else {
            throw ProcessRunnerError.failed(status: 1, message: "无法读取 Tauri Updater 更新清单。")
        }
        return manifest
    }
}

enum TauriHomepage {
    static func url(
        downloadPage: URL?,
        releaseNotesURL: URL?,
        packageURL: URL?,
        endpoint: URL?
    ) -> URL? {
        if let downloadPage {
            return githubRepositoryHomepage(from: downloadPage) ?? siteHomepage(from: downloadPage)
        }

        for url in [releaseNotesURL, packageURL, endpoint].compactMap({ $0 }) {
            if let homepage = githubRepositoryHomepage(from: url) {
                return homepage
            }
        }

        return releaseNotesURL.flatMap(siteHomepage(from:))
    }

    static func githubRepositoryHomepage(from url: URL) -> URL? {
        GitHubRepository(url: url)?.homepageURL
    }

    private static func siteHomepage(from url: URL) -> URL? {
        guard SecureUpdateURL.https(url) != nil, let host = url.host?.lowercased() else {
            return nil
        }
        if isAssetHost(host) {
            return nil
        }

        var components = URLComponents()
        components.scheme = "https"
        components.host = url.host
        return components.url.flatMap(SecureUpdateURL.https)
    }

    private static func isAssetHost(_ host: String) -> Bool {
        let firstLabel = host.split(separator: ".").first.map(String.init)?.lowercased() ?? ""
        return ["assets", "cdn", "dl", "download", "downloads", "releases", "static"].contains(
            firstLabel
        )
    }

}

struct TauriUpdateCatalog: Equatable, Sendable {
    struct Release: Equatable, Sendable {
        var version: String
        var manifestURL: URL
    }

    var releases: [Release]

    func latestManifestURL(includesPrereleases: Bool = false) -> URL? {
        let stable = releases.filter { !VersionComparator.isPrerelease($0.version) }
        let pool = includesPrereleases || stable.isEmpty ? releases : stable
        return pool.max { lhs, rhs in
            if VersionComparator.isNewer(rhs.version, than: lhs.version) {
                return true
            }
            if VersionComparator.isNewer(lhs.version, than: rhs.version) {
                return false
            }
            return lhs.version < rhs.version
        }?.manifestURL
    }

    static func parse(_ data: Data) -> TauriUpdateCatalog? {
        guard
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let rawReleases = json["versions"] as? [[String: Any]]
        else {
            return nil
        }

        let releases = rawReleases.compactMap { raw -> Release? in
            let version = (raw["version"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines)
            let manifest = (raw["manifest"] as? String)?.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard
                let version, !version.isEmpty,
                let manifest,
                let manifestURL = SecureUpdateURL.https(string: manifest)
            else {
                return nil
            }
            return Release(version: version, manifestURL: manifestURL)
        }

        guard !releases.isEmpty else {
            return nil
        }
        return TauriUpdateCatalog(releases: releases)
    }
}
