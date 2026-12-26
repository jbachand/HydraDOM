// swift-tools-version: 6.2
import Foundation
import PackageDescription

// HydraDOM draws web pages natively on iOS. Its one dependency is Just, the JavaScript engine page scripts run on.
//
// Just builds with an unsafe compiler flag in release, which SwiftPM accepts only from a dependency pinned to a branch or
// a revision; the same therefore holds for this package. To build against a local checkout of Just, set
// HYDRADOM_JUST_PATH to its path before resolving.
let just: Package.Dependency = ProcessInfo.processInfo.environment["HYDRADOM_JUST_PATH"]
    .map { .package(name: "Just", path: $0) } ?? .package(url: "https://github.com/jbachand/Just", branch: "main")

let package = Package(
    name: "HydraDOM",
    platforms: [.iOS("26.2")],
    products: [.library(name: "HydraDOM", targets: ["HydraDOM"])],
    dependencies: [just],
    targets: [
        .target(
            name: "HydraDOM",
            dependencies: [.product(name: "Just", package: "Just")],
            resources: [.process("Render/Metal/HydraMetalShaders.metal")],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .defaultIsolation(MainActor.self),
                .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
                .enableUpcomingFeature("InferIsolatedConformances"),
                .enableUpcomingFeature("InferSendableFromCaptures"),
                .enableUpcomingFeature("GlobalActorIsolatedTypesUsability"),
                .enableUpcomingFeature("DisableOutwardActorInference"),
                .enableUpcomingFeature("MemberImportVisibility"),
            ]
        ),
    ]
)
