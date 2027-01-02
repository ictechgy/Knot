// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Checks only: the iOS viewer and the Mac host in one macOS test process. Products are
// built from `macos/Package.swift` and the steps in `ios/README.md`. Always pass an
// external --scratch-path, so that no .build directory appears in the checkout.
let pairing = ProcessInfo.processInfo.environment["KNOT_NATIVE_PAIRING_LIBDIR"] ?? "KNOT_NATIVE_PAIRING_LIBDIR-is-not-set"

let package = Package(
    name: "KnotNativeIOSChecks",
    platforms: [.macOS("26.0")],
    targets: [
        .systemLibrary(name: "CKnotPairing", path: "macos/Sources/CKnotPairing"),
        .target(name: "KnotNativeCore", dependencies: ["CKnotPairing"], path: "macos/Sources/KnotNativeCore", linkerSettings: [
            .unsafeFlags([pairing + "/libKnotNativePairing.a", pairing + "/libcrypto.a"]), .linkedLibrary("c++")
        ]),
        .target(name: "KnotNativeApple", dependencies: ["KnotNativeCore"], path: "macos/Sources/KnotNativeApple"),
        .target(name: "KnotNativeHost", dependencies: ["KnotNativeCore", "KnotNativeApple"], path: "macos/Sources/KnotNativeHost"),
        // Everything but the UIKit files, which only the iOS SDK can compile.
        .target(name: "KnotNativeIOS", dependencies: ["KnotNativeCore"], path: "ios/Sources/KnotNativeIOS",
                exclude: ["IOSConnectSheet.swift", "IOSTouchCanvas.swift", "IOSViewerApp.swift"]),
        .testTarget(name: "KnotNativeIOSTests", dependencies: ["KnotNativeCore", "KnotNativeApple", "KnotNativeHost", "KnotNativeIOS"],
                    path: "ios/Tests/KnotNativeIOSTests")
    ],
    swiftLanguageModes: [.v6]
)
