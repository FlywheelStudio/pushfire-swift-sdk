// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PushFire",
    platforms: [.iOS(.v16)],
    products: [
        .library(name: "PushFire", targets: ["PushFire"]),
        .library(name: "PushFireFirebaseAuth", targets: ["PushFireFirebaseAuth"]),
        .library(name: "PushFireSupabaseAuth", targets: ["PushFireSupabaseAuth"]),
        // Link this product into a Notification Service Extension target. It has no
        // dependency on Firebase and uses only extension-safe API.
        .library(
            name: "PushFireNotificationExtension",
            targets: ["PushFireNotificationExtension"]
        ),
    ],
    dependencies: [
        .package(url: "https://github.com/firebase/firebase-ios-sdk.git", from: "12.0.0"),
        .package(url: "https://github.com/supabase/supabase-swift.git", from: "2.50.0"),
    ],
    targets: [
        // Push analytics code that the app and the notification extension share. Not a
        // product. Foundation only, so it is safe to link into an app extension.
        .target(
            name: "PushFireAnalyticsCore",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PushFire",
            dependencies: [
                "PushFireAnalyticsCore",
                .product(name: "FirebaseMessaging", package: "firebase-ios-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PushFireNotificationExtension",
            dependencies: ["PushFireAnalyticsCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PushFireFirebaseAuth",
            dependencies: [
                "PushFire",
                .product(name: "FirebaseAuth", package: "firebase-ios-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .target(
            name: "PushFireSupabaseAuth",
            dependencies: [
                "PushFire",
                .product(name: "Supabase", package: "supabase-swift"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PushFireTests",
            dependencies: ["PushFire", "PushFireAnalyticsCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PushFireNotificationExtensionTests",
            dependencies: ["PushFireNotificationExtension", "PushFireAnalyticsCore"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PushFireFirebaseAuthTests",
            dependencies: [
                "PushFireFirebaseAuth",
                "PushFire",
                .product(name: "FirebaseAuth", package: "firebase-ios-sdk"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .testTarget(
            name: "PushFireSupabaseAuthTests",
            dependencies: [
                "PushFireSupabaseAuth",
                "PushFire",
                .product(name: "Supabase", package: "supabase-swift"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
