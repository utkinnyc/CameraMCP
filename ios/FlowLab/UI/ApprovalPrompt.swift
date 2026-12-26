import UIKit

/// The "Allow Claude?" question when an app signs in to the hub (HubOAuth). A system alert on
/// the topmost screen, so it shows over the camera, the Hub sheet or anything else that's open.
@MainActor
enum ApprovalPrompt {
    private static weak var shown: UIAlertController?
    private static var shownID: String?

    /// Show `request`, or nothing. Called whenever the first waiting request changes.
    static func sync(_ request: HubOAuth.Request?, oauth: HubOAuth?) {
        guard shownID != request?.id else { return }
        let old = shown
        shown = nil
        shownID = nil
        guard let request, let oauth else {
            old?.dismiss(animated: true)
            return
        }
        let alert = UIAlertController(
            title: "Allow \(request.clientName) to use CameraMCP?",
            message: "Code \(request.code): check the browser shows the same code.\n\nThe code goes back to \(request.site). "
                + "It can then use the camera, \(AddOns.anyGimbalOn ? "the gimbal " : "")and the motion sensors while this app is open. "
                + "You can remove it any time in Connect.",
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Don't Allow", style: .cancel) { _ in
            answered(request.id)
            oauth.deny(request.id)
        })
        let allow = UIAlertAction(title: "Allow", style: .default) { _ in
            answered(request.id)
            oauth.allow(request.id)
        }
        alert.addAction(allow)
        alert.preferredAction = allow
        shown = alert
        shownID = request.id
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        if let old {
            old.dismiss(animated: true) { present(alert) }
        } else {
            present(alert)
        }
    }

    private static func answered(_ id: String) {
        if shownID == id {
            shown = nil
            shownID = nil
        }
    }

    /// Presents on the topmost screen; waits out an alert or sheet that is still animating away.
    private static func present(_ alert: UIAlertController, attempt: Int = 0) {
        guard shown === alert, alert.presentingViewController == nil else { return }
        guard let top = topController(), !top.isBeingDismissed, !top.isBeingPresented, !(top is UIAlertController) else {
            if attempt < 20 {
                Task {
                    try? await Task.sleep(for: .milliseconds(250))
                    present(alert, attempt: attempt + 1)
                }
            }
            return
        }
        top.present(alert, animated: true)
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        return top
    }
}
