// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Keyline",
    platforms: [.macOS("14.2")],
    products: [
        .executable(name: "Keyline", targets: ["Keyline"]),
        .executable(name: "KeylineHIDHelper", targets: ["KeylineHIDHelper"]),
        .executable(name: "KeylineHIDHelperInstall", targets: ["KeylineHIDHelperInstallCLI"]),
        .executable(name: "KeylinePointerCLI", targets: ["KeylinePointerCLI"])
    ],
    targets: [
        .target(name: "KeylineInput"),
        .target(name: "KeylineHIDProtocol"),
        .target(name: "KeylineHIDHelperInstall", dependencies: ["KeylineHIDProtocol", "KeylineHIDHelperCore"]),
        .executableTarget(
            name: "KeylineHIDHelperInstallCLI",
            dependencies: ["KeylineHIDHelperInstall", "KeylineHIDProtocol"],
            path: "Sources/KeylineHIDHelperInstallCLI"
        ),
        .target(name: "KeylineHIDHelperCore", dependencies: ["KeylineHIDProtocol"]),
        .target(name: "KeylinePointerModule"),
        .executableTarget(name: "KeylinePointerCLI", dependencies: ["KeylinePointerModule"]),
        .executableTarget(
            name: "KeylineHIDHelper",
            dependencies: ["KeylineHIDProtocol", "KeylineHIDHelperCore"],
            path: "Sources/KeylineHIDHelper"
        ),
        .testTarget(name: "KeylinePointerModuleTests", dependencies: ["KeylinePointerModule"]),
        .testTarget(name: "KeylineInputTests", dependencies: ["KeylineInput"]),
        .testTarget(
            name: "KeylineHIDHelperTests",
            dependencies: ["KeylineHIDProtocol", "KeylineHIDHelperCore", "KeylineHIDHelperInstall"]
        ),
        .executableTarget(
            name: "Keyline", dependencies: ["KeylineInput", "KeylinePointerModule", "KeylineHIDProtocol", "KeylineHIDHelperInstall"],
            path: "Sources/Keyline",
            swiftSettings: [.define("DEBUG", .when(configuration: .debug))]
        )
    ]
)
