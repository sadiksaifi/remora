// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "RemoraKit",
    platforms: [.macOS("26.0")],
    products: [
        .library(name: "RemoraCore", targets: ["RemoraCore"]),
        .library(name: "RemoraControl", targets: ["RemoraControl"]),
        .library(name: "RDPSession", targets: ["RDPSession"]),
        .library(name: "VNCSession", targets: ["VNCSession"]),
    ],
    dependencies: [
        .package(url: "https://github.com/kishikawakatsumi/KeychainAccess", from: "4.2.2"),
        .package(url: "https://github.com/corvus-dotnet/corvus-json-schema-swift.git", exact: "0.1.3"),
    ],
    targets: [
        .binaryTarget(name: "LibVNCClient", path: "../../Vendor/build/LibVNCClient.xcframework"),
        .target(name: "CVNCBridge", dependencies: ["LibVNCClient", "FreeRDP"], linkerSettings: [.linkedLibrary("z")]),
        .target(name: "VNCSession", dependencies: ["RemoraCore", "CVNCBridge", "CFreeRDPBridge"]),
        .testTarget(name: "VNCSessionTests", dependencies: ["VNCSession"], resources: [.copy("Fixtures")]),
        .binaryTarget(name: "FreeRDP", path: "../../Vendor/build/FreeRDP.xcframework"),
        .target(
            name: "CFreeRDPBridge",
            dependencies: ["FreeRDP"],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("IOKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreServices"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
            ]
        ),
        .target(name: "RemoraControl"),
        .testTarget(name: "RemoraControlTests", dependencies: ["RemoraControl"]),
        .target(
            name: "RDPSession",
            dependencies: ["RemoraCore", "CFreeRDPBridge"]
        ),
        .target(
            name: "RemoraCore",
            dependencies: [
                .product(name: "KeychainAccess", package: "KeychainAccess"),
                .product(name: "CorvusJsonSchema", package: "corvus-json-schema-swift"),
            ]
        ),
        // FreeRDP's CPU conversion of H.264 pictures, the reference for H264Renderer's tests.
        .target(name: "CFreeRDPReference", dependencies: ["FreeRDP"], path: "Tests/CFreeRDPReference"),
        // A session with FreeRDP's GDI and a graphics channel without a server, for the video module's tests.
        .target(name: "CFreeRDPGraphics", dependencies: ["CFreeRDPBridge", "FreeRDP"], path: "Tests/CFreeRDPGraphics"),
        // An RDP server in the test process, built on FreeRDP's peer API, for RDPSession's tests.
        .target(name: "CFreeRDPTestServer", dependencies: ["FreeRDP"], path: "Tests/CFreeRDPTestServer"),
        .testTarget(name: "RDPSessionTests", dependencies: ["RDPSession", "RemoraCore", "CFreeRDPBridge", "CFreeRDPTestServer"]),
        .testTarget(
            name: "RemoraCoreTests",
            dependencies: ["RemoraCore", "RemoraControl", "CFreeRDPBridge", "CVNCBridge", "CFreeRDPReference", "CFreeRDPGraphics"],
            resources: [.copy("CursorReference")]),
    ],
    swiftLanguageModes: [.v6]
)

for target in package.targets where target.type != .binary {
    target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
    target.cSettings = (target.cSettings ?? []) + [.treatAllWarnings(as: .error)]
}
