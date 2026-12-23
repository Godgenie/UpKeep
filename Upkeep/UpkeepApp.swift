import SwiftUI

@main
struct UpkeepApp: App {
    @NSApplicationDelegateAdaptor(UpkeepAppDelegate.self) private var appDelegate
    private let applicationIconClient = ApplicationIconClient.live()
    @State private var githubAccount = GitHubAccount.shared

    init() {
        // Run once per launch, independently of window creation and account loading.
        Task.detached(priority: .utility) {
            PrivilegedHelperConnection.prepareIfBundled()
            UpdateWorkingDirectory.removeAbandoned()
        }
    }

    var body: some Scene {
        WindowGroup("Upkeep") {
            UpkeepRootView()
                .frame(minWidth: 880, minHeight: 560)
                .environment(\.applicationIconClient, applicationIconClient)
                .environment(githubAccount)
        }
        .defaultSize(width: 1160, height: 760)
        .windowResizability(.contentMinSize)

        Settings {
            UpkeepSettingsView()
                .environment(githubAccount)
        }
        .windowResizability(.contentSize)
    }
}

final class UpkeepAppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillTerminate(_ notification: Notification) {
        // Otherwise a Homebrew check keeps running, and downloading, after Upkeep quits.
        ProcessRunner.stopCommandsForQuit()
    }
}
