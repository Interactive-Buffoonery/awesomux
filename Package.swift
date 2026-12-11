// swift-tools-version: 6.3

import PackageDescription

#if os(Linux)
    // Portable subset — only the bridge helper's dependency graph builds on
    // Linux; the app graph needs AppKit/GhosttyKit. Keep target definitions in
    // sync with the macOS branch below when touching shared targets.
    let package = Package(
        name: "awesoMux",
        products: [
            .executable(name: "awesoMuxBridgeHelper", targets: ["awesoMuxBridgeHelper"])
        ],
        targets: [
            .target(name: "UnicodeHygiene"),
            .target(
                name: "AwesoMuxBridgeProtocol",
                dependencies: ["UnicodeHygiene"]
            ),
            .target(
                name: "AwesoMuxBridgeHelperSupport",
                dependencies: ["AwesoMuxBridgeProtocol"]
            ),
            .executableTarget(
                name: "awesoMuxBridgeHelper",
                dependencies: ["AwesoMuxBridgeProtocol", "AwesoMuxBridgeHelperSupport"],
                path: "Sources/awesoMuxBridgeHelper"
            ),
            .target(
                name: "AwesoMuxTestSupport",
                path: "Tests/AwesoMuxTestSupport",
                // Source-curated rather than whole-directory, because some of
                // the directory cannot build here at all: DomainTestSupport.swift
                // imports AwesoMuxCore, UnixSocketClient.swift imports Darwin,
                // and neither is in this graph. For everything
                // else the rule is add-on-demand — a portable file earns a line
                // only when a Linux-lane test target actually needs it, never
                // merely because it would compile. Portable but deliberately
                // absent today: ProcessBoundedWait.swift, ProcessOutputCapture.swift,
                // RealSpawnTimeout.swift, ShellWait.swift.
                sources: [
                    "AsyncGate.swift",
                    "BoundedSignal.swift",
                    "EventRecorder.swift",
                    "TemporaryDirectory.swift",
                    "TestClock.swift",
                    "TestScheduler.swift",
                    "Wait.swift",
                ]
            ),
            .testTarget(
                name: "UnicodeHygieneTests",
                dependencies: ["UnicodeHygiene"]
            ),
            .testTarget(
                name: "AwesoMuxBridgeProtocolTests",
                dependencies: ["AwesoMuxBridgeProtocol"]
            ),
            .testTarget(
                name: "AwesoMuxBridgeHelperSupportTests",
                dependencies: ["AwesoMuxBridgeHelperSupport", "AwesoMuxBridgeProtocol", "AwesoMuxTestSupport"]
            ),
        ]
    )
#else
    let package = Package(
        name: "awesoMux",
        defaultLocalization: "en",
        platforms: [
            .macOS(.v15)
        ],
        products: [
            .executable(name: "awesoMux", targets: ["awesoMux"]),
            .executable(name: "awesoMuxAgentHook", targets: ["awesoMuxAgentHook"]),
            .executable(name: "awesoMuxBridgeHelper", targets: ["awesoMuxBridgeHelper"]),
            .executable(name: "awesomux-agent", targets: ["awesomux-agent"]),
            .library(name: "AwesoMuxCore", targets: ["AwesoMuxCore"]),
            .library(name: "AwesoMuxConfig", targets: ["AwesoMuxConfig"]),
            .library(name: "DesignSystem", targets: ["DesignSystem"]),
        ],
        dependencies: [
            .package(
                url: "https://github.com/Interactive-Buffoonery/awesomux-companion.git",
                revision: "8b6b97bd2e0e7caa77321884cd2df0d301c12270"
            ),
            .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"),
            .package(url: "https://github.com/mattt/swift-toml.git", from: "2.0.0"),
            .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.8.0"),
        ],
        targets: [
            .executableTarget(
                name: "awesoMux",
                dependencies: [
                    "AwesoMuxBridgeProtocol",
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                    "AwesoMuxLocalAPI",
                    "AwesoMuxLocalAPIAccess",
                    "AwesoMuxLocalAPICredentials",
                    "AwesoMuxCore",
                    "AwesoMuxConfig",
                    "DesignSystem",
                    "SecureFileIO",
                    "UnicodeHygiene",
                    "GhosttyKit",
                    "GhosttyKitLinker",
                    .product(name: "Sparkle", package: "Sparkle"),
                ]
            ),
            .target(
                name: "AwesoMuxLocalAPI",
                dependencies: [.product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion")]
            ),
            .target(
                name: "AwesoMuxLocalAPICredentials",
                dependencies: ["AwesoMuxLocalAPI"],
                linkerSettings: [.linkedFramework("Security")]
            ),
            .target(
                name: "AwesoMuxLocalAPIAccess",
                dependencies: [
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                    "AwesoMuxConfig",
                    "AwesoMuxLocalAPI",
                    "AwesoMuxLocalAPICredentials",
                    "SecureFileIO",
                    "UnicodeHygiene",
                ]
            ),
            .executableTarget(
                name: "local-api-e2e",
                dependencies: [
                    "AwesoMuxBridgeProtocol", "AwesoMuxCore", "AwesoMuxLocalAPI", "AwesoMuxLocalAPIAccess",
                    "AwesoMuxLocalAPICredentials",
                    "AwesoMuxTestSupport",
                ],
                path: "Tests/awesoMuxTests/LocalAPIE2E"
            ),
            .executableTarget(
                name: "companion-pairing-e2e",
                dependencies: [
                    "AwesoMuxCore",
                    "AwesoMuxLocalAPI", "AwesoMuxLocalAPIAccess",
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                ],
                path: "script/companion-pairing-e2e",
                linkerSettings: [.linkedFramework("Network"), .linkedFramework("Security")]
            ),
            .executableTarget(
                name: "awesomux-agent",
                dependencies: ["AwesoMuxLocalAPI", "AwesoMuxLocalAPICredentials"]
            ),
            .target(
                name: "AwesoMuxConfig",
                dependencies: [
                    "SecureFileIO",
                    "UnicodeHygiene",
                    .product(name: "TOML", package: "swift-toml"),
                ]
            ),
            .target(
                name: "AwesoMuxCore",
                dependencies: [
                    "AwesoMuxBridgeProtocol",
                    "AwesoMuxLocalAPI",
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                    "SecureFileIO",
                    "UnicodeHygiene",
                    .product(name: "Markdown", package: "swift-markdown"),
                ],
                linkerSettings: [.linkedLibrary("sqlite3")]
            ),
            .target(
                name: "AwesoMuxBridgeProtocol",
                dependencies: ["UnicodeHygiene"]
            ),
            .target(
                name: "AwesoMuxAgentHookSupport",
                dependencies: ["AwesoMuxBridgeProtocol", "AwesoMuxCore"]
            ),
            .target(
                name: "AwesoMuxBridgeHelperSupport",
                dependencies: ["AwesoMuxBridgeProtocol"]
            ),
            .executableTarget(
                name: "awesoMuxAgentHook",
                dependencies: ["AwesoMuxCore", "AwesoMuxAgentHookSupport"],
                path: "Sources/AwesoMuxAgentHook"
            ),
            .executableTarget(
                name: "awesoMuxBridgeHelper",
                dependencies: ["AwesoMuxBridgeProtocol", "AwesoMuxBridgeHelperSupport"],
                path: "Sources/awesoMuxBridgeHelper"
            ),
            .target(name: "UnicodeHygiene"),
            .target(
                name: "DesignSystem",
                resources: [.copy("Resources/Fonts")]
            ),
            .target(name: "SecureFileIO"),
            .target(
                name: "AwesoMuxTestSupport",
                dependencies: ["AwesoMuxBridgeProtocol", "AwesoMuxCore"],
                path: "Tests/AwesoMuxTestSupport"
            ),
            .target(
                name: "AwesoMuxAppKitTestHost",
                path: "Tests/AwesoMuxAppKitTestHost",
                linkerSettings: [.linkedFramework("AppKit")]
            ),
            .systemLibrary(
                name: "GhosttyKit",
                path: "Sources/GhosttyKit"
            ),
            .target(
                name: "GhosttyKitLinker",
                linkerSettings: [
                    .linkedFramework("Carbon"),
                    .linkedFramework("CoreFoundation"),
                    .linkedFramework("CoreGraphics"),
                    .linkedFramework("CoreText"),
                    .linkedFramework("CoreVideo"),
                    // Transitive: libghostty's imgui_impl_osx.o references GCController.
                    // ReleaseFast surfaced the unresolved symbol that Debug let pass.
                    .linkedFramework("GameController"),
                    .linkedFramework("IOSurface"),
                    .linkedFramework("Metal"),
                    .linkedFramework("QuartzCore"),
                    .linkedLibrary("c++"),
                    .linkedLibrary("stdc++"),
                    // SwiftPM evaluates unsafeFlags paths as package-root-relative. These
                    // intentionally point into .build/ghostty, which
                    // script/build_ghostty_xcframework.sh produces for local builds.
                    // Because .build/ is user-writable, this linker setup is appropriate
                    // only for trusted local/dev/CI checkouts. The macos-arm64 artifact
                    // path is intentional: awesoMux is Apple Silicon-only for now.
                    // SwiftPM never stats the -force_load archive, so a rebuilt
                    // libghostty-fat.a does not relink: delete the stale awesoMux binary.
                    // Do not reintroduce the deprecated ld_classic without current
                    // linker output proving a new blocker.
                    .unsafeFlags([
                        "-Xlinker",
                        "-force_load",
                        "-Xlinker",
                        // ghostty >= #12653 combines libghostty + all C/C++ deps
                        // (imgui, freetype, glslang, sentry, …) into one archive
                        // (`ghostty-internal` → libghostty-internal-fat.a, copied
                        // here as libghostty-fat.a). Force-loading it alone replaces
                        // the old fat-plus-15-individual-archives list; the split
                        // also dropped libutfcpp.a entirely.
                        ".build/ghostty/GhosttyKit.xcframework/macos-arm64/libghostty-fat.a",
                    ]),
                ]
            ),
            .testTarget(
                name: "AwesoMuxCoreTests",
                dependencies: [
                    "AwesoMuxBridgeProtocol", "AwesoMuxCore", "AwesoMuxLocalAPI", "AwesoMuxTestSupport",
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                ]
            ),
            .testTarget(
                name: "AwesoMuxConfigTests",
                dependencies: ["AwesoMuxConfig", "AwesoMuxTestSupport"]
            ),
            .testTarget(
                name: "AwesoMuxAgentHookSupportTests",
                dependencies: ["AwesoMuxAgentHookSupport", "AwesoMuxBridgeProtocol", "AwesoMuxCore", "AwesoMuxTestSupport"]
            ),
            .testTarget(
                name: "AwesoMuxBridgeHelperSupportTests",
                dependencies: ["AwesoMuxBridgeHelperSupport", "AwesoMuxBridgeProtocol", "AwesoMuxTestSupport"]
            ),
            .testTarget(
                name: "AwesoMuxBridgeProtocolTests",
                dependencies: ["AwesoMuxBridgeProtocol"]
            ),
            .testTarget(
                name: "UnicodeHygieneTests",
                dependencies: ["UnicodeHygiene"]
            ),
            .testTarget(
                name: "SecureFileIOTests",
                dependencies: ["SecureFileIO", "AwesoMuxTestSupport"]
            ),
            .testTarget(
                name: "awesoMuxTests",
                dependencies: [
                    "awesoMux", "AwesoMuxBridgeProtocol", "AwesoMuxBridgeHelperSupport", "AwesoMuxCore", "AwesoMuxTestSupport",
                    "AwesoMuxAppKitTestHost", "DesignSystem", "AwesoMuxLocalAPI", "AwesoMuxLocalAPIAccess",
                    .product(name: "AwesoMuxCompanionProtocol", package: "awesomux-companion"),
                ],
                exclude: ["LocalAPIE2E"]
            ),
            .testTarget(
                name: "DesignSystemTests",
                dependencies: ["DesignSystem"]
            ),
        ]
    )
#endif
