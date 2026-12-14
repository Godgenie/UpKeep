import Foundation
import XCTest

@testable import Upkeep

/// Tauri's dynamic update servers, such as CrabNebula's that Cap uses: the request names
/// the target and the installed version, and the answer is one package or a 204.
final class TauriDynamicUpdateServerTests: XCTestCase {
    private let feed = URL(
        string: "https://cdn.crabnebula.app/update/cap/cap/darwin-aarch64/0.7.0")!
    private let answer = Data(
        #"""
        {"version":"0.7.1","notes":"","pub_date":"2026-12-13T16:32:31.486Z",
         "url":"https://cdn.crabnebula.app/asset/01M9QZT5708FF35KMFS34QKJ8V?from=%7B%7D",
         "signature":"dW50cnVzdGVkIGNvbW1lbnQ="}
        """#.utf8)

    func testReadsTheOnePackageTheServerChose() throws {
        let manifest = try XCTUnwrap(TauriUpdateManifest.parse(answer))

        XCTAssertEqual(manifest.version, "0.7.1")
        XCTAssertNil(manifest.notes)
        XCTAssertNotNil(manifest.publicationDate)
        XCTAssertTrue(manifest.platforms.isEmpty)
        // The server chose it for the requested target, though its URL names no package.
        for architecture in [MacCPUArchitecture.arm64, .x64] {
            XCTAssertEqual(
                manifest.selectedPlatform(architecture: architecture)?.url.host,
                "cdn.crabnebula.app")
        }
        XCTAssertNil(TauriUpdateManifest.parse(Data(#"{"version":"0.7.1"}"#.utf8)))
    }

    func testAnInstalledVersionTheServerAnswersWith204IsCurrent() async {
        let provider = TauriUpdateProvider(fetchResponse: { _ in (204, Data()) })
        var application = cap(version: "0.7.1")
        application.status = .updateAvailable
        application.latestVersion = "0.7.2"

        let checked = await provider.check(application)

        XCTAssertEqual(checked.status, .upToDate)
        XCTAssertEqual(checked.latestVersion, "0.7.1")
        XCTAssertFalse(checked.canAutomaticallyUpdate)
    }

    func testAnOlderVersionGetsTheServersPackage() async {
        let feed = feed
        let answer = answer
        let provider = TauriUpdateProvider(fetchResponse: { url in
            url == feed ? (200, answer) : nil
        })

        let checked = await provider.check(cap(version: "0.7.0"))

        XCTAssertEqual(checked.status, .updateAvailable)
        XCTAssertEqual(checked.latestVersion, "0.7.1")
        XCTAssertTrue(checked.canAutomaticallyUpdate)
    }

    func testAnErrorStatusIsNotTakenForCurrent() async {
        let provider = TauriUpdateProvider(fetchResponse: { _ in (400, Data()) })

        let checked = await provider.check(cap(version: "0.7.0"))

        guard case .unavailable = checked.status else {
            return XCTFail("Expected the source to be unavailable, got \(checked.status)")
        }
    }

    func testCapsRuleAsksCrabNebulaForThisMacsTarget() throws {
        let match = try XCTUnwrap(
            UpdateSourceRuleSet.builtIn.match(
                configurationIdentifier: "rule:cap", bundleIdentifier: "so.cap.desktop"))
        for (architecture, target) in [
            (MacCPUArchitecture.arm64, "darwin-aarch64"), (.x64, "darwin-x86_64"),
        ] {
            let values = match.values(
                version: "0.7.1", build: "0.7.1", bundleIdentifier: "so.cap.desktop",
                architecture: architecture)
            let configuration = try XCTUnwrap(match.configuration(values: values))
            XCTAssertEqual(configuration.mechanism, .tauri)
            XCTAssertEqual(
                configuration.feedURL?.absoluteString,
                "https://cdn.crabnebula.app/update/cap/cap/\(target)/0.7.1")
            XCTAssertEqual(configuration.homepageURL?.absoluteString, "https://cap.so")
            XCTAssertEqual(
                match.releaseNotesURL(values: values, latestVersion: "0.7.2")?.absoluteString,
                "https://github.com/CapSoftware/Cap/releases/tag/cap-v0.7.2")
        }
    }

    private func cap(version: String) -> AppRecord {
        AppRecord(
            name: "Cap",
            bundleIdentifier: "so.cap.desktop",
            applicationURL: URL(fileURLWithPath: "/nonexistent/Cap.app"),
            currentVersion: version,
            updateConfiguration: UpdateConfiguration(
                mechanism: .tauri, feedURL: feed, identifier: "rule:cap"),
            status: .checking)
    }
}
