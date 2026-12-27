import NetworkExtension
import SwiftUI

@main
struct SlateTunnelApp: App {
    @StateObject private var model = VPNModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            #if SLATE_SCREENSHOTS && targetEnvironment(simulator)
            // Isolated screenshots never refresh from the Keychain or start a VPN.
            Dashboard(model: model)
                .allowsHitTesting(false)
                .preferredColorScheme(model.screenshotDark ? .dark : .light)
            #else
            Dashboard(model: model)
                .task(id: scenePhase) {
                    if scenePhase == .active { await model.refresh() }
                }
                .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange).receive(on: RunLoop.main)) { notification in
                    model.updateConnectionStatus(changedConnection: notification.object as? NEVPNConnection)
                }
            #endif
        }
    }
}
