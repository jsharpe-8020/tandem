// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "tandem",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "TandemCore", targets: ["TandemCore"]),
        .executable(name: "tandem", targets: ["tandem"]),
        .executable(name: "tandem-tests", targets: ["tandem-tests"]),
        .executable(name: "tandem-fixture", targets: ["tandem-fixture"]),
        .executable(name: "tandem-hid-probe", targets: ["tandem-hid-probe"]),
        .executable(name: "tandem-menubar", targets: ["tandem-menubar"])
    ],
    targets: [
        .target(
            name: "CTandemFast",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O3"])
            ],
            cxxSettings: [
                .unsafeFlags(["-O3", "-std=c++17"])
            ],
            linkerSettings: [
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .target(
            name: "TandemCore",
            dependencies: ["CTandemFast"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("JavaScriptCore"),
                .linkedFramework("OSAKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("Vision")
            ]
        ),
        .executableTarget(
            name: "tandem",
            dependencies: ["TandemCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "tandem-tests",
            dependencies: ["TandemCore", "CTandemFast"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "tandem-fixture",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .executableTarget(
            name: "tandem-hid-probe",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon")
            ]
        ),
        .executableTarget(
            name: "tandem-menubar",
            dependencies: ["TandemCore"],
            path: "Sources/TandemMenuBar",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        )
    ]
)
