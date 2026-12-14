// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "TermbridgeCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "Termbridge", targets: ["Termbridge"])
    ],
    targets: [
        .target(
            name: "Termbridge",
            path: "Termbridge",
            exclude: [
                "App",
                "Assets.xcassets",
                "AgentChat/AgentChatScreen.swift",
                "AgentChat/AgentChatViewModel.swift",
                "AgentChat/AgentChatWebView.swift",
                "Browser",
                "Info.plist",
                "Termbridge.entitlements",
                "Networking",
                "Peer",
                "Preview",
                "Resources",
                "Terminal/TerminalWebView.swift",
                "Views",
                "Voice"
            ],
            sources: [
                "Models/SessionInfo.swift",
                "Models/ThemePreference.swift",
                "Models/TerminalTheme.swift",
                "Models/BrainTimelineState.swift",
                "Models/MarkdownBlocks.swift",
                "Models/SelectedAssetStore.swift",
                "Models/AudioRingBuffer.swift",
                "Models/VoiceAuraDynamics.swift",
                "Models/GlobalCallState.swift",
                "Models/ArtifactPreviewModel.swift",
                "Models/RemoteBrowserPolicy.swift",
                "Models/RemoteDesktopTier.swift",
                "Models/PhoneActionRequest.swift",
                "Models/AgentBrand.swift",
                "Models/SharedIncomingPayload.swift",
                "AgentChat/AgentChatState.swift",
                "Models/AppNavigation.swift",
                "Models/AgentCompletionTracker.swift",
                "Models/AgentLiveActivityAttributes.swift",
                "Terminal/ComposerPayload.swift",
                "Terminal/ComposerAttachment.swift",
                "Terminal/TerminalKeyModifiers.swift",
                "Review/ReviewPresentation.swift",
                "Review/ReviewNavigatorPresentation.swift",
                "Review/ReviewFileIcon.swift",
                "Review/ReviewSyntaxHighlighter.swift",
                "Protocol/FrameCodec.swift",
                "Protocol/MessagePack.swift",
                "Security/ArtifactCrypto.swift",
                "Security/ConnectionSettings.swift",
                "Security/PairingCode.swift",
                "Security/HMACHelper.swift"
            ]
        ),
        .testTarget(
            name: "TermbridgeTests",
            dependencies: ["Termbridge"],
            path: "TermbridgeTests"
        )
    ]
)
