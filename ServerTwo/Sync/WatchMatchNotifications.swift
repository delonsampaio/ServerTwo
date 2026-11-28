#if canImport(WatchConnectivity)
import Foundation
import UIKit
import UserNotifications
import WatchConnectivity
import PickleballKit

/// The notification for a match started on the Apple Watch while this app is
/// not on screen: "Following your Watch match" (followed automatically; a tap
/// opens the scoreboard) or "Match on your Watch" with Follow and Not now.
/// Local notifications only: the Watch's message wakes the app, which posts it.
@MainActor
final class WatchMatchNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let offerCategory = "watchMatchOffer"
    static let followAction = "follow"
    static let notNowAction = "notNow"
    private nonisolated static let matchIDKey = "matchID"

    private let controller: ActiveMatchController
    private let center = UNUserNotificationCenter.current()

    /// Created in `MyApp.init`, so a Follow tapped while the app was closed
    /// reaches it on that launch.
    init(controller: ActiveMatchController) {
        self.controller = controller
        super.init()
        center.delegate = self
        // Follow opens the app: that is also when the Lock Screen Live
        // Activity can start.
        let follow = UNNotificationAction(identifier: Self.followAction, title: "Follow", options: [.foreground])
        let notNow = UNNotificationAction(identifier: Self.notNowAction, title: "Not Now", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.offerCategory, actions: [follow, notNow], intentIdentifiers: [])
        ])
    }

    /// Only while the app is not on screen: in the app, Home or the
    /// scoreboard already shows the match.
    func announce(_ state: LiveMatchState, followed: Bool) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = followed ? "Following your Watch match" : "Match on your Watch"
        content.body = followed
            ? "\(state.teamAName) vs \(state.teamBName). Tap to see the score."
            : "\(state.teamAName) vs \(state.teamBName). Follow it on this iPhone?"
        content.sound = .default
        content.userInfo = [Self.matchIDKey: state.matchID.uuidString]
        if !followed { content.categoryIdentifier = Self.offerCategory }
        center.add(UNNotificationRequest(identifier: "watchMatch-\(state.matchID.uuidString)", content: content, trigger: nil))
    }

    /// Asked once, when there is a Watch with the app on it (so a phone without
    /// one never sees the question).
    func requestPermissionIfUseful() async {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated,
              WCSession.default.isWatchAppInstalled else { return }
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    // MARK: UNUserNotificationCenterDelegate

    // Completion-handler forms, not the `async` ones: UIKit's handler must be
    // called on the main thread (it updates the app snapshot and asserts the
    // thread), and a nonisolated `async` method finishes on a background
    // thread, so a tap on the notification crashed the app (build 17).

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let action = response.actionIdentifier
        let id = (response.notification.request.content.userInfo[Self.matchIDKey] as? String)
            .flatMap(UUID.init(uuidString:))
        Task { @MainActor in
            if let id { self.handle(action: action, matchID: id) }
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        // In the app, Home or the scoreboard shows it.
        DispatchQueue.main.async { completionHandler([]) }
    }

    private func handle(action: String, matchID: UUID) {
        switch action {
        case Self.followAction: controller.requestFollow(matchID: matchID)
        case Self.notNowAction: controller.declineFollow(matchID: matchID)
        default: break   // a tap only opens the app (Home shows the offer, or the match is followed)
        }
    }
}
#endif
