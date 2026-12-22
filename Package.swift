// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ToolulaAI",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ToolulaCore", targets: ["ToolulaCore"]),
        .executable(name: "toolula", targets: ["toolula"]),
        .executable(name: "ToolulaAI", targets: ["ToolulaAI"])
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6")
    ],
    targets: [
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15"
        ),
        .target(
            name: "ToolulaCore",
            dependencies: ["SwiftTerm"],
            path: "Sources/ToolulaCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "toolula",
            dependencies: ["ToolulaCore"],
            path: "Sources/toolula"
        ),
        .executableTarget(
            name: "ToolulaAI",
            dependencies: ["ToolulaCore", "SwiftTerm", "Sparkle"],
            path: "Sources/ToolulaAI",
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"]),
                .linkedFramework("AVKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("WebKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .testTarget(
            name: "ToolulaCoreTests",
            dependencies: ["ToolulaCore"],
            path: "Tests/ToolulaCoreTests"
        ),
        .testTarget(
            name: "ToolulaAITests",
            dependencies: ["ToolulaAI", "ToolulaCore"],
            path: "Tests/ToolulaAITests"
        )
    ]
)
