// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NextcloudFolderSync",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "NextcloudFolderSync",
            path: "Sources/NextcloudFolderSync"
        )
    ]
)
