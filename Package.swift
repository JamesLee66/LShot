// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LShot",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "LShotCore", targets: ["LShotCore"]),
        .library(name: "LShotGraphics", targets: ["LShotGraphics"]),
        .library(name: "LShotAutomation", targets: ["LShotAutomation"]),
        .library(name: "LShotCapture", targets: ["LShotCapture"]),
        .library(name: "LShotOverlay", targets: ["LShotOverlay"]),
        .library(name: "LShotAnnotate", targets: ["LShotAnnotate"]),
        .library(name: "LShotScrolling", targets: ["LShotScrolling"]),
        .library(name: "LShotIntelligence", targets: ["LShotIntelligence"]),
        .library(name: "LShotRecording", targets: ["LShotRecording"]),
        .library(name: "LShotStudio", targets: ["LShotStudio"]),
        .executable(name: "LShot", targets: ["LShotApp"]),
        .executable(name: "lshot-cli", targets: ["LShotCLI"]),
        .executable(name: "lshot-tests", targets: ["LShotTestsRunner"])
    ],
    targets: [
        .target(
            name: "LShotCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotGraphics",
            dependencies: ["LShotCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotAutomation",
            dependencies: ["LShotCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotCapture",
            dependencies: ["LShotCore", "LShotGraphics"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotOverlay",
            dependencies: ["LShotCore", "LShotGraphics"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotAnnotate",
            dependencies: ["LShotCore", "LShotGraphics"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotScrolling",
            dependencies: ["LShotCore", "LShotGraphics", "LShotCapture"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotIntelligence",
            dependencies: ["LShotCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotRecording",
            dependencies: ["LShotCore", "LShotGraphics", "LShotCapture"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "LShotStudio",
            dependencies: ["LShotCore", "LShotGraphics", "LShotAnnotate", "LShotRecording"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "LShotApp",
            dependencies: [
                "LShotCore",
                "LShotGraphics",
                "LShotAutomation",
                "LShotCapture",
                "LShotOverlay",
                "LShotAnnotate",
                "LShotScrolling",
                "LShotIntelligence",
                "LShotRecording",
                "LShotStudio"
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "LShotCLI",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "LShotTestsRunner",
            dependencies: [
                "LShotCore",
                "LShotGraphics",
                "LShotAutomation",
                "LShotCapture",
                "LShotOverlay",
                "LShotAnnotate",
                "LShotScrolling",
                "LShotIntelligence",
                "LShotRecording",
                "LShotStudio"
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
