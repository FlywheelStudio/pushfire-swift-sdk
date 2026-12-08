import Foundation

/// Finds out whether the app bundle contains a Notification Service Extension.
///
/// PushFire stores the result on the device row. It shows which installations can report
/// exact delivery.
enum NotificationExtensionDetector {
    static let serviceExtensionPoint = "com.apple.usernotifications.service"

    /// Looks in the app's `PlugIns` directory for an `.appex` whose Info.plist declares the
    /// notification service extension point.
    ///
    /// - Parameter plugInsURL: `Bundle.main.builtInPlugInsURL` in the app. Injected so tests
    ///   can point it at a directory they build.
    static func hasNotificationServiceExtension(
        plugInsURL: URL?,
        fileManager: FileManager = .default
    ) -> Bool {
        guard let plugInsURL,
            let entries = try? fileManager.contentsOfDirectory(
                at: plugInsURL,
                includingPropertiesForKeys: nil
            )
        else { return false }

        return entries.contains { entry in
            entry.pathExtension == "appex"
                && extensionPoint(ofBundleAt: entry) == serviceExtensionPoint
        }
    }

    private static func extensionPoint(ofBundleAt url: URL) -> String? {
        // iOS bundles are flat. The second path covers a macOS-style bundle.
        let candidates = [
            url.appendingPathComponent("Info.plist"),
            url.appendingPathComponent("Contents/Info.plist"),
        ]
        for candidate in candidates {
            guard let data = try? Data(contentsOf: candidate),
                let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
                    as? [String: Any],
                let extensionInfo = plist["NSExtension"] as? [String: Any]
            else { continue }
            return extensionInfo["NSExtensionPointIdentifier"] as? String
        }
        return nil
    }
}
