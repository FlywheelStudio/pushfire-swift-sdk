import Foundation
import Testing

@testable import PushFire

/// Builds a `PlugIns` directory the way Xcode lays one out in an iOS app bundle.
private struct PlugInsDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pushfire-plugins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func addBundle(
        _ name: String,
        extensionPoint: String?,
        format: PropertyListSerialization.PropertyListFormat = .binary
    ) throws {
        let bundle = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        var plist: [String: Any] = ["CFBundleIdentifier": "com.example.app.\(name)"]
        if let extensionPoint {
            plist["NSExtension"] = ["NSExtensionPointIdentifier": extensionPoint]
        }
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: format, options: 0)
        try data.write(to: bundle.appendingPathComponent("Info.plist"))
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}

@Test func detectsANotificationServiceExtension() throws {
    let plugIns = try PlugInsDirectory()
    defer { plugIns.remove() }
    try plugIns.addBundle("Widget.appex", extensionPoint: "com.apple.widgetkit-extension")
    try plugIns.addBundle(
        "NotificationService.appex", extensionPoint: "com.apple.usernotifications.service")

    #expect(NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: plugIns.url))
}

@Test func detectsAnExtensionWithAnXMLInfoPlist() throws {
    let plugIns = try PlugInsDirectory()
    defer { plugIns.remove() }
    try plugIns.addBundle(
        "NotificationService.appex",
        extensionPoint: "com.apple.usernotifications.service",
        format: .xml
    )

    #expect(NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: plugIns.url))
}

@Test func otherExtensionsAreNotANotificationServiceExtension() throws {
    let plugIns = try PlugInsDirectory()
    defer { plugIns.remove() }
    try plugIns.addBundle("Widget.appex", extensionPoint: "com.apple.widgetkit-extension")
    // The content extension has a similar identifier. It does not run on delivery.
    try plugIns.addBundle(
        "Content.appex", extensionPoint: "com.apple.usernotifications.content-extension")
    try plugIns.addBundle("NoExtensionKey.appex", extensionPoint: nil)

    #expect(!NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: plugIns.url))
}

@Test func onlyAppexBundlesCount() throws {
    let plugIns = try PlugInsDirectory()
    defer { plugIns.remove() }
    try plugIns.addBundle(
        "NotificationService.framework", extensionPoint: "com.apple.usernotifications.service")

    #expect(!NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: plugIns.url))
}

@Test func appWithoutPlugInsHasNoExtension() throws {
    let plugIns = try PlugInsDirectory()
    defer { plugIns.remove() }
    let missing = plugIns.url.appendingPathComponent("does-not-exist")

    #expect(!NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: nil))
    #expect(!NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: missing))
    #expect(!NotificationExtensionDetector.hasNotificationServiceExtension(plugInsURL: plugIns.url))
}
