// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ConverseCore",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [.library(name: "ConverseCore", targets: ["ConverseCore"])],
    targets: [
        .target(name: "ConverseCore", path: "Core"),
        .testTarget(
            name: "ConverseCoreTests", dependencies: ["ConverseCore"], path: ".",
            exclude: ["Core", "App/CallKitCall.swift", "App/ContentView.swift",
                      "App/ConverseApp.swift", "App/StartConversationIntent.swift",
                      "App/CarPlaySceneDelegate.swift", "App/Converse.entitlements",
                      "App/Info.plist", "Converse.xcodeproj",
                      "README.md", "project.yml", "scripts", "Shared", "Widgets"],
            sources: ["Tests", "App/WebSocketTransport.swift", "App/AppleSpeechCapture.swift", "App/PCMPlayer.swift"]
        )
    ]
)
