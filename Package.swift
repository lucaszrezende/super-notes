// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "SuperNotes",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "SuperNotes", targets: ["SuperNotes"])
    ],
    targets: [
        .executableTarget(
            name: "SuperNotes",
            path: "Sources/SuperNotes",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("EventKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("NaturalLanguage")
            ]
        )
    ]
)
