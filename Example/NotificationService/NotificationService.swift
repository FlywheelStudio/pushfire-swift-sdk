import PushFireNotificationExtension

/// Reports `delivered` to PushFire for every PushFire push, then shows it. The App Group
/// comes from the `PushFireAppGroup` key of this extension's Info.plist; the app passes the
/// same group to `PushFireConfiguration(appGroup:)`.
final class NotificationService: PushFireNotificationService {}
