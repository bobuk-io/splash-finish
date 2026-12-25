// swift-tools-version: 5.10
import PackageDescription

let kit = { (name: String) in Target.Dependency.product(name: name, package: "BobukKit") }

let package = Package(
    name: "SplashFinish",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "SplashFinish", targets: ["SplashFinish"])],
    dependencies: [
        // Package.resolved holds the one kit revision, also for Scripts/release; Scripts/check.sh moves it.
        .package(url: "https://github.com/bobuk-io/BobukKit.git", branch: "main"),
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .target(name: "SplashFinishCore", dependencies: [kit("BobukCore")]),
        .executableTarget(name: "SplashFinish",
                          dependencies: ["SplashFinishCore", .product(name: "Sparkle", package: "Sparkle"),
                                         kit("BobukCore"), kit("BobukSystem"), kit("BobukUI"), kit("BobukUpdates")],
                          resources: [.copy("Resources/Integrations"), .copy("Resources/Orca")]),
        .testTarget(name: "SplashFinishCoreTests", dependencies: ["SplashFinishCore", kit("BobukCore")]),
        .testTarget(name: "SplashFinishTests", dependencies: ["SplashFinish", kit("BobukCore"), kit("BobukSystem"),
                                                              kit("BobukUI"), kit("BobukUpdates")]),
        // End-to-end questions with real agents: SPLASH_FINISH_E2E=1 against a mock model server,
        // LiveQuestionsTests only with SPLASH_FINISH_LIVE=1 against real models (docs/testing.md).
        .testTarget(name: "SplashFinishE2ETests", dependencies: ["SplashFinish", "SplashFinishCore"])
    ]
)
