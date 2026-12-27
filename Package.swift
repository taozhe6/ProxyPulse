// swift-tools-version: 6.0

import PackageDescription

let cltFrameworks = "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
let cltUsrLib = "/Library/Developer/CommandLineTools/Library/Developer/usr/lib"

let package = Package(
    name: "ProxyPulseCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "ProxyPulseCore", targets: ["ProxyPulseCore"]),
    ],
    targets: [
        .target(
            name: "ProxyPulseCore",
            path: ".",
            exclude: [
                "ProxyPulse.swift",
                "Tests",
                "docs",
                "dist",
                "Proxy Pulse.app",
                "ProxyPulse-v3.2.zip",
                "README.md",
                "Info.plist",
                "build.sh",
                "run-tests.sh",
                "screenshot.png",
                ".DS_Store",
            ],
            sources: [
                "ProxyPulseCore.swift",
                "ProxyPulseRemote.swift",
                "ProxyPulseDiagnosticsPresentation.swift",
            ]
        ),
        .testTarget(
            name: "ProxyPulseCoreTests",
            dependencies: ["ProxyPulseCore"],
            path: "Tests/ProxyPulseCoreTests",
            resources: [.copy("Fixtures")],
            swiftSettings: [
                .unsafeFlags([
                    "-F", cltFrameworks,
                    "-Xfrontend", "-disable-cross-import-overlays",
                ]),
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-F", cltFrameworks,
                    "-framework", "Testing",
                    "-Xlinker", "-rpath",
                    "-Xlinker", cltFrameworks,
                    "-Xlinker", "-rpath",
                    "-Xlinker", cltUsrLib,
                ]),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
