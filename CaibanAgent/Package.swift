// swift-tools-version:5.9
// CaibanAgent: the one background hardware agent of 菜板 Workstation.
// Build: swift build -c release   Test: swift test
import PackageDescription

let package = Package(
    name: "CaibanAgent",
    platforms: [.macOS(.v14)],
    targets: [
        // Two small Objective-C shims around an optional SkyLight class (moved from menu/*.m).
        .target(name: "CaibanObjC", path: "Sources/CaibanObjC",
                linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("ApplicationServices")]),
        // Every module lives here, one directory each:
        // Config, Sampler, PeerLink, MouseHID, VN11, Spaces, Windows, HubClient (+ Support, Agent).
        .target(name: "CaibanAgentKit", dependencies: ["CaibanObjC"], path: "Sources/CaibanAgentKit",
                swiftSettings: [.unsafeFlags(["-swift-version", "5"])],
                linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("Carbon"), .linkedFramework("ScreenCaptureKit")]),
        .executableTarget(name: "CaibanAgent", dependencies: ["CaibanAgentKit"], path: "Sources/CaibanAgent",
                          swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
        .testTarget(name: "CaibanAgentKitTests", dependencies: ["CaibanAgentKit"], path: "Tests/CaibanAgentKitTests",
                    resources: [.copy("Fixtures")],
                    swiftSettings: [.unsafeFlags(["-swift-version", "5"])]),
    ]
)
