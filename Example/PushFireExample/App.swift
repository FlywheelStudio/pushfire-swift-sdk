import FirebaseCore
import PushFire
import SwiftUI
import UIKit
import UserNotifications

extension Notification.Name {
    /// Posted with the `URL` of a push link the person tapped.
    static let pushLinkOpened = Notification.Name("PushFireExample.pushLinkOpened")
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // The SDK does not call this for you — configure Firebase in your own app.
        FirebaseApp.configure()
        // Set before launch ends, or iOS drops the tap that started the app.
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // The person tapped a notification. Safe before `configure` completes: the SDK keeps
    // the `opened` receipt until it is ready. The SDK does not open the link.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let link = PushFire.notificationOpened(from: response)?.link else { return }
        await MainActor.run {
            NotificationCenter.default.post(name: .pushLinkOpened, object: link)
            if link.scheme == "https" || link.scheme == "http" {
                UIApplication.shared.open(link)
            }
        }
    }

    // Show pushes while the app is in the foreground too.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

@main
struct PushFireExampleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
