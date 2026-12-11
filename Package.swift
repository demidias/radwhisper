// swift-tools-version: 5.10
import PackageDescription

// Le cœur (post-traitement, macros, garde-fous) est pur Foundation : il se
// compile et se teste partout. L'application et l'outil en ligne de commande
// dépendent de WhisperKit / AppKit et ne sont déclarés que sur macOS.

var products: [Product] = [
    .library(name: "RadWhisperCore", targets: ["RadWhisperCore"]),
]
var dependencies: [Package.Dependency] = []
var targets: [Target] = [
    .target(name: "RadWhisperCore", path: "Sources/RadWhisperCore"),
    // Vérifications : `swift run rw-checks` (sans XCTest ni Swift Testing,
    // indisponibles avec les seuls outils en ligne de commande de macOS)
    .executableTarget(
        name: "rw-checks",
        dependencies: ["RadWhisperCore"],
        path: "Tests/RadWhisperCoreChecks"
    ),
]

#if os(macOS)
dependencies.append(
    .package(url: "https://github.com/argmaxinc/WhisperKit.git", from: "1.1.1")
)
products += [
    .executable(name: "RadWhisper", targets: ["RadWhisper"]),
    .executable(name: "radwhisper-cli", targets: ["radwhisper-cli"]),
]
targets += [
    .target(
        name: "RadWhisperEngine",
        dependencies: [
            "RadWhisperCore",
            .product(name: "WhisperKit", package: "WhisperKit"),
        ],
        path: "Sources/RadWhisperEngine"
    ),
    .executableTarget(
        name: "RadWhisper",
        dependencies: ["RadWhisperCore", "RadWhisperEngine"],
        path: "Sources/RadWhisper"
    ),
    .executableTarget(
        name: "radwhisper-cli",
        dependencies: ["RadWhisperCore", "RadWhisperEngine"],
        path: "Sources/radwhisper-cli"
    ),
]
#else
// Hors macOS : outil CLI limité au post-traitement de texte
products.append(.executable(name: "radwhisper-cli", targets: ["radwhisper-cli"]))
targets.append(
    .executableTarget(
        name: "radwhisper-cli",
        dependencies: ["RadWhisperCore"],
        path: "Sources/radwhisper-cli"
    )
)
#endif

let package = Package(
    name: "RadWhisper",
    platforms: [.macOS(.v14)],
    products: products,
    dependencies: dependencies,
    targets: targets
)
