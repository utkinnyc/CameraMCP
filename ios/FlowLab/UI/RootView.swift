import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(HubClient.self) private var hub
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch model.role {
            case nil: WelcomeView()
            case .client where hub.address == nil: PairingView(isOnboarding: true)
            default: CameraScreen()
            }
        }
        .background(Theme.bg)
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.scenePhaseChanged(phase)
        }
        // An app signing in to the hub (Claude's connector): ask the person, wherever they are.
        .onChange(of: model.labHub?.oauth.pending.first, initial: true) { _, request in
            ApprovalPrompt.sync(request, oauth: model.labHub?.oauth)
        }
    }
}
