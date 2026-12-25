// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PortholeKit",
    platforms: [.macOS(.v15), .visionOS(.v26), .iOS(.v26)],
    products: [.library(name: "PortholeKit", targets: ["PortholeKit"])],
    targets: [
        // Moonlight's network core, copied in by update-core.sh, plus Apple crypto in place of OpenSSL.
        .target(
            name: "CMoonlight",
            exclude: ["update-core.sh", "core/LICENSE.txt", "core/enet/LICENSE", "core/nanors/LICENSE"],
            cSettings: [
                .headerSearchPath("core/src"),
                .headerSearchPath("core/enet/include"),
                .headerSearchPath("core/nanors"),
                .headerSearchPath("core/nanors/deps"),
                .headerSearchPath("core/nanors/deps/obl"),
                .define("NDEBUG"),
                .define("__APPLE_USE_RFC_3542", to: "1"),
                .define("HAS_SOCKLEN_T", to: "1"),
                .define("HAS_FCNTL", to: "1"),
                .define("HAS_IOCTL", to: "1"),
                .define("HAS_POLL", to: "1"),
                .define("HAS_GETADDRINFO", to: "1"),
                .define("HAS_GETNAMEINFO", to: "1"),
                .define("HAS_INET_PTON", to: "1"),
                .define("HAS_INET_NTOP", to: "1"),
                .define("HAS_MSGHDR_FLAGS", to: "1"),
            ]
        ),
        .target(name: "PortholeKit", dependencies: ["CMoonlight"]),
        // A Mac command-line client that streams without a headset. See README.
        .executableTarget(name: "porthole-probe", dependencies: ["PortholeKit"]),
        .testTarget(name: "PortholeKitTests", dependencies: ["PortholeKit", "CMoonlight"], exclude: ["Fixtures"]),
    ]
)
