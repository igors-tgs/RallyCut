import Sparkle
import SwiftUI

/// In-app updates from GitHub Releases. Off in builds without an update address (see packaging/release.conf).
@MainActor enum Updates {
    static let controller: SPUStandardUpdaterController? =
        Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") == nil ? nil
        : SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
}

struct UpdateCommands: View {
    @State private var automatic = Updates.controller?.updater.automaticallyChecksForUpdates ?? false

    var body: some View {
        if let c = Updates.controller {
            Button("Check for Updates...") { c.checkForUpdates(nil) }
            Toggle("Check for Updates Automatically", isOn: $automatic)
                .onChange(of: automatic) { _, on in c.updater.automaticallyChecksForUpdates = on }
        }
    }
}
