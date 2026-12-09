// swift-tools-version:5.9
// The platform-independent core of the Kaya app: payload encoding, window maths, sync engine, retry rules
// and on-device state. It uses Foundation only, so `swift test` runs it on a Mac or Linux without Xcode.
// HealthKit, Keychain, SwiftUI and background tasks live in ../Kaya and use this package.
import PackageDescription

let package = Package(
    name: "KayaCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "KayaCore", targets: ["KayaCore"])],
    targets: [
        .target(name: "KayaCore"),
        .testTarget(name: "KayaCoreTests", dependencies: ["KayaCore"]),
    ]
)
