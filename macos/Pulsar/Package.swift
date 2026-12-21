// swift-tools-version: 6.1
import PackageDescription
import Foundation

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "Pulsar",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Hummingbird — SSWG-endorsed lightweight HTTP server. Used to host
        // the local API (/speak, /queue, /cache, /settings, /events, …)
        // inside the app process so we can retire the standalone Python
        // daemon. Keeping the HTTP surface preserves say.sh + Stop hook
        // compatibility while collapsing to a single binary.
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", from: "2.0.0"),
        // Sparkle — in-app auto-update. Re-added after the 0.2.0 removal:
        // the prior attempt dyld-crashed because the framework was linked
        // but never embedded at Contents/Frameworks with a matching rpath.
        // build-pulsar-app.sh + package-dmg.yml now embed + sign it, and
        // the -rpath linker flag below bakes @executable_path/../Frameworks
        // into the binary so dyld resolves the embedded framework.
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.0"),
        // Kokoro-82M on-device TTS (Apache-2.0), the OPT-IN second voice engine.
        // Vendored under Vendor/ rather than fetched by URL — see that package's
        // Package.swift for why. Pulls mlx-swift transitively; note that
        // `swift build` CANNOT compile MLX's Metal shaders, so the build script
        // fetches a matching prebuilt mlx.metallib (scripts/fetch-mlx-metallib.sh)
        // and places it beside the binary. Without it MLX fails at RUNTIME while
        // the build still exits 0.
        .package(path: "Vendor/kokoro-swift"),
        .package(path: "Vendor/kokoro-swift/Packages/Misaki"),
        // Direct (not just transitive-via-Kokoro) so KokoroVoiceClient can import
        // MLX and BOUND ITS MEMORY. MLX's memoryLimit defaults to 1.5x the device's
        // max recommended working set — multiple GB on a unified-memory Mac — which
        // let a burst of syntheses swap the machine out from under itself
        // (13.7GB of 15.4GB swap, observed 13 Aug 2026). Must stay pin-compatible
        // with the exact version Vendor/kokoro-swift requires.
        .package(url: "https://github.com/ml-explore/mlx-swift.git", exact: "0.31.3"),
    ],
    targets: [
        .target(name: "ChatPTY", path: "ChatPTY", publicHeadersPath: "include"),
        .target(name: "HangBacktrace", path: "HangBacktrace", publicHeadersPath: "include"),
        .executableTarget(
            name: "Pulsar",
            dependencies: [
                "HangBacktrace",
                "ChatPTY",
                .product(name: "Hummingbird", package: "hummingbird"),
                .product(name: "Sparkle", package: "Sparkle"),
                // Package identity for a path dependency is the DIRECTORY name
                // ("kokoro-swift"), not the `Package(name:)` inside it ("Kokoro").
                .product(name: "Kokoro", package: "kokoro-swift"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "Misaki", package: "Misaki"),
            ],
            path: "Sources",
            resources: [
                .copy("Resources/cast.json"),
                .copy("Resources/pronunciations.default.json"),
                .copy("Resources/Icons"),
                .copy("Resources/Brand"),
                .copy("Resources/Fonts"),
                .copy("Resources/AppIcon.icns"),
                // OrbitLogo images — copied as plain PNGs to the resource bundle,
                // then explicitly placed in Contents/Resources/ by build-pulsar-app.sh
                // so Bundle.main can find them via NSImage(named:).
                .copy("Resources/OrbitLogo.png"),
                .copy("Resources/OrbitLogo@2x.png"),
                .copy("Resources/OrbitLogo@3x.png"),
                // Orbit planet glyph (from Orbit's own logo file) as template
                // images: the 18pt menu-bar item and the in-app mark.
                .copy("Resources/OrbitMenuTemplate.png"),
                .copy("Resources/OrbitMenuTemplate@2x.png"),
                .copy("Resources/OrbitMark.png"),
                .copy("Resources/OrbitMark@2x.png"),
                .copy("Resources/OrbitMark@3x.png"),
                // Pulsar mouth sprites — 5 rendered frames of one robot, mouth
                // closed (0) → full open (4). PortraitView crossfades adjacent
                // frames by amplitude. Placed in Contents/Resources/ by the
                // build script so Bundle.main finds them via NSImage(named:).
                .copy("Resources/pulsar-mouth-0.png"),
                .copy("Resources/pulsar-mouth-1.png"),
                .copy("Resources/pulsar-mouth-2.png"),
                .copy("Resources/pulsar-mouth-3.png"),
                .copy("Resources/pulsar-mouth-4.png"),
                // Blink frame — same robot, eyes closed (eyebrows kept). Briefly
                // crossfaded over the closed mouth frame during speech pauses.
                .copy("Resources/pulsar-blink.png"),
                // Sub-agent drone frames — 6 sibling robots (voyager/sentinel/
                // nova/nebula/echo/atlas), each 5 mouth frames (0 closed → 4 open)
                // + a blink, same scheme as Pulsar. PortraitView loads them per drone.
                .copy("Resources/voyager-mouth-0.png"),
                .copy("Resources/voyager-mouth-1.png"),
                .copy("Resources/voyager-mouth-2.png"),
                .copy("Resources/voyager-mouth-3.png"),
                .copy("Resources/voyager-mouth-4.png"),
                .copy("Resources/voyager-blink.png"),
                .copy("Resources/sentinel-mouth-0.png"),
                .copy("Resources/sentinel-mouth-1.png"),
                .copy("Resources/sentinel-mouth-2.png"),
                .copy("Resources/sentinel-mouth-3.png"),
                .copy("Resources/sentinel-mouth-4.png"),
                .copy("Resources/sentinel-blink.png"),
                .copy("Resources/nova-mouth-0.png"),
                .copy("Resources/nova-mouth-1.png"),
                .copy("Resources/nova-mouth-2.png"),
                .copy("Resources/nova-mouth-3.png"),
                .copy("Resources/nova-mouth-4.png"),
                .copy("Resources/nova-blink.png"),
                .copy("Resources/nebula-mouth-0.png"),
                .copy("Resources/nebula-mouth-1.png"),
                .copy("Resources/nebula-mouth-2.png"),
                .copy("Resources/nebula-mouth-3.png"),
                .copy("Resources/nebula-mouth-4.png"),
                .copy("Resources/nebula-blink.png"),
                .copy("Resources/echo-mouth-0.png"),
                .copy("Resources/echo-mouth-1.png"),
                .copy("Resources/echo-mouth-2.png"),
                .copy("Resources/echo-mouth-3.png"),
                .copy("Resources/echo-mouth-4.png"),
                .copy("Resources/echo-blink.png"),
                .copy("Resources/atlas-mouth-0.png"),
                .copy("Resources/atlas-mouth-1.png"),
                .copy("Resources/atlas-mouth-2.png"),
                .copy("Resources/atlas-mouth-3.png"),
                .copy("Resources/atlas-mouth-4.png"),
                .copy("Resources/atlas-blink.png"),
                .copy("Resources/iris-mouth-0.png"),
                .copy("Resources/iris-mouth-1.png"),
                .copy("Resources/iris-mouth-2.png"),
                .copy("Resources/iris-mouth-3.png"),
                .copy("Resources/iris-mouth-4.png"),
                .copy("Resources/iris-blink.png"),
                .copy("Resources/meridian-mouth-0.png"),
                .copy("Resources/meridian-mouth-1.png"),
                .copy("Resources/meridian-mouth-2.png"),
                .copy("Resources/meridian-mouth-3.png"),
                .copy("Resources/meridian-mouth-4.png"),
                .copy("Resources/meridian-blink.png"),
                .copy("Resources/vector-mouth-0.png"),
                .copy("Resources/vector-mouth-1.png"),
                .copy("Resources/vector-mouth-2.png"),
                .copy("Resources/vector-mouth-3.png"),
                .copy("Resources/vector-mouth-4.png"),
                .copy("Resources/vector-blink.png"),
                // Claude Code voice-integration payload — the skill, the hooks,
                // say.sh + CANON.md + voices.json. Bundled verbatim so a DMG-only
                // user (no repo) can one-click install Pulsar's Claude integration
                // from inside the app. The whole directory is copied into the SPM
                // resource bundle, then build-pulsar-app.sh re-syncs it from the
                // repo (so it never goes stale) and lifts it into
                // Contents/Resources/claude-integration/ for ClaudeIntegrationInstaller.
                .copy("Resources/claude-integration"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-sectcreate",
                              "-Xlinker", "__TEXT",
                              "-Xlinker", "__info_plist",
                              "-Xlinker", "\(packageDir)/Info.plist",
                              // Resolve the embedded Sparkle.framework at runtime
                              // from the .app bundle's Frameworks dir.
                              "-Xlinker", "-rpath",
                              "-Xlinker", "@executable_path/../Frameworks"])
            ],
            plugins: [.plugin(name: "SourcePolicyPlugin")]
        ),
        .plugin(name: "SourcePolicyPlugin", capability: .buildTool(), path: "Plugins/SourcePolicyPlugin"),
        .testTarget(
            name: "PulsarTests",
            dependencies: ["Pulsar"],
            path: "Tests",
            exclude: ["DroneLifecycleTests.swift", "Fixtures", "HarnessStubs"],
            sources: ["ColourThemeTests.swift", "AppearanceSettingTests.swift", "LiveUpdatePerformanceTests.swift", "BackgroundCostPerformanceTests.swift", "MainWindowPerformanceTests.swift", "ModuleSystemTests.swift", "SessionDiscoveryTests.swift", "LiveFeedLaneTests.swift", "OffscreenTestWindow.swift", "CommandCentreLayerTests.swift", "InflightFixTests.swift", "SetupStatusTests.swift", "LiveSessionsTests.swift", "LiveSessionPresentationTests.swift", "SubagentMapLabelTests.swift", "TuckAwayTests.swift", "ClaudeWriteGuardTests.swift", "SessionLinkTests.swift", "CommandCentrePolishTests.swift", "HardeningR2Tests.swift", "UserPhotoTests.swift", "WorkloadRemovalTests.swift", "SpeechRevealTests.swift", "SpeakingCardTests.swift", "PanelKeyEquivalentTests.swift", "FrameSourcePolicyTests.swift", "VoiceFixTests.swift", "PreloadTests.swift", "HotfixTests.swift", "SourcePolicy.swift", "MissionsTests.swift", "RAMReadersTests.swift", "SessionLauncherTests.swift", "SessionNamingTests.swift", "UISnapshotHarness.swift", "NativeChatTests.swift", "ArtifactCardTests.swift", "NativeChatRemoteTests.swift", "ClaudeAccountsTests.swift", "AccountRoutingTests.swift", "AnswerInboxTests.swift", "MissionRemoteDeliveryTests.swift", "MissionFixturePage.swift", "PulsarSpawnTests.swift", "WaveAGateTests.swift", "StallRecoveryTests.swift", "SessionLoopRecoveryTests.swift", "PermissionWaitTests.swift", "PermissionCardTests.swift", "VoiceChatMeetingTests.swift", "RoutingPolicyTests.swift", "ModelWatchTests.swift", "SystemHealthTests.swift", "LiveMapBaselineFixture.swift", "LiveMapTests.swift", "MapLivenessTests.swift", "MapSpeechTests.swift", "MapAllAgentsTests.swift", "WorkerCastingTests.swift", "WorkerCastingLabels.swift", "WorkLogTests.swift", "MissionLinksTests.swift", "ModuleFillTests.swift", "ModuleNewColumnTests.swift", "UserWaitsTests.swift", "AgentsFeedTests.swift", "CastColourTests.swift", "MapLiveTests.swift", "MapSeatMergeTests.swift", "AgentStageTests.swift", "SetupOnceTests.swift", "TestDefaults.swift", "AgentPanelLoopTests.swift", "SavedViewTests.swift", "ModuleFillShots.swift", "MapMotionTests.swift", "MapZoomTests.swift", "StackedMapTests.swift", "OrchestratorHubTests.swift", "ShellProgressTests.swift", "MapTruthTests.swift", "CastStageRecordingTests.swift", "PolishLaneTests.swift", "VoiceHotfixTests.swift", "VoiceComposerTests.swift", "OrchestratorActionTests.swift", "LaunchRequestCardTests.swift", "NeedsYouActionTests.swift", "LocalEventsTests.swift", "NeedsHotfixTests.swift", "WebDownloadTests.swift", "ModuleDragTests.swift", "SevenDayWindowTests.swift", "SevenDayColdReadTests.swift", "ToolbarThemeTests.swift", "AgentPortraitHoverTests.swift", "DelegationInstallTests.swift", "ChatDesignReviewCaptureTests.swift", "OrchestratorRetryTests.swift", "FullScreenTests.swift", "ModuleTitleOnceTests.swift", "SupportDevelopmentTests.swift", "OrbitDictationTests.swift", "ModuleLoadingTests.swift", "VoiceCloseAndQuitTests.swift", "WebModuleLoadTests.swift", "DroneContextTests.swift", "ActivityScrubberTests.swift", "UsageLimitEventTests.swift", "DronesSettingsTests.swift", "OnboardingTeamStepsTests.swift", "PulsarSeatNameTests.swift", "SlackVisibilityMigrationTests.swift", "InterfaceScaleTests.swift", "ModuleLayoutLoopTests.swift", "LayoutEventTests.swift", "PulsarModuleFillTests.swift", "ModuleGridTests.swift", "InterfaceSizeSettingTests.swift", "LayoutRemoteTests.swift", "ChatRenderingTests.swift", "ChatMessageActionsTests.swift", "ChatRenderingCaptureTests.swift", "ChatComposerTests.swift", "ChatComposerCaptureTests.swift", "ChatHistoryTests.swift", "ChatProviderTests.swift", "ChatHistoryCaptureTests.swift", "ChatPolishTests.swift", "SeatRotationTests.swift", "LeanSetupTests.swift", "SecurityHardeningTests.swift", "CodexExecProviderTests.swift", "VoiceVolumeTests.swift"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
