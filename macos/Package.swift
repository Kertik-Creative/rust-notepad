// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacNotepad",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MacNotepadCore", targets: ["MacNotepadCore"]),
        .executable(name: "MacNotepad", targets: ["MacNotepadApp"]),
    ],
    targets: [
        .target(
            name: "MacNotepadCore",
            path: "Sources/MacNotepadCore"
        ),
        .executableTarget(
            name: "MacNotepadApp",
            dependencies: ["MacNotepadCore"],
            path: "Sources/MacNotepadApp"
        ),
        .executableTarget(
            name: "MacNotepadSelfTest",
            dependencies: ["MacNotepadCore"],
            path: "Tests/MacNotepadTests"
        ),
    ]
)
