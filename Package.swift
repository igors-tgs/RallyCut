// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "RallyCut",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "RallyCut",
            dependencies: ["Sparkle"],
            path: "Sources/RallyCut",
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        // In-app updates. The official prebuilt release, pinned by its checksum.
        .binaryTarget(
            name: "Sparkle",
            url: "https://github.com/sparkle-project/Sparkle/releases/download/2.11.0/Sparkle-for-Swift-Package-Manager.zip",
            checksum: "f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15")
    ]
)
