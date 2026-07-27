// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SummarizationHarness",
    platforms: [
        .macOS(.v26)
    ],
    targets: [
        .executableTarget(
            name: "SummarizationHarness",
            path: "Sources/SummarizationHarness",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info.plist"
                ])
            ]
        )
    ]
)
