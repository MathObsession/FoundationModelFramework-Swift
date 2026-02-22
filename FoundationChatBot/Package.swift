// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "FoundationChatBot",
    platforms: [
        .macOS("16.0") // FoundationModels framework requires macOS 16+ per WWDC25
    ],
    targets: [
        .executableTarget(
            name: "FoundationChatBot"
        ),
        .executableTarget(
            name: "FoundationChatBotApp"
        )
    ]
)
