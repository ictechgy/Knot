# Knot for iPhone and iPad: viewer foundation

Experimental iOS and iPadOS 18+ viewer for the Mac and Windows native hosts. Swift 6, no third-party code.

| File | Role |
|---|---|
| `IOSPinnedTLSChannel.swift` | Pinned TLS connection, packet reader |
| `IOSVideoRenderer.swift` | H.264 into `AVSampleBufferDisplayLayer` |
| `IOSTrustedStore.swift` | Saved hosts in the Keychain, trusted reconnect (port 48635) |
| `IOSViewerModel.swift` | Session, input writer, network and lifecycle handling |
| `IOSTouchCanvas.swift` | Touch, pointer, wheel, hardware and soft keyboard |
| `IOSViewerApp.swift` | SwiftUI app |

## Sharing KnotNativeCore

The core has one copy, in `native-engine/macos/Sources/KnotNativeCore`. It is not copied here, and it is not linked with a symlink, because the source check rejects every symlink. SwiftPM cannot reference sources outside a package, so there is no `Package.swift` here either. Both folders go to the compiler directly: the core first as module `KnotNativeCore`, then the app against it.

Leave `PairingCrypto.swift` out. It needs `libKnotNativePairing.a`, which is not built for iOS yet.

## Simulator

From the repository root. Everything is written to `/tmp`; never build inside `native-engine/ios` or `native-engine/macos`.

```sh
OUT=/tmp/knot-ios; APP=$OUT/Knot.app; mkdir -p $APP
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path); TARGET=arm64-apple-ios18.0-simulator
CORE=$(ls native-engine/macos/Sources/KnotNativeCore/*.swift | grep -v PairingCrypto.swift)

xcrun --sdk iphonesimulator swiftc -sdk $SDK -target $TARGET -swift-version 6 -O -wmo -parse-as-library -static \
  -emit-library -emit-module -module-name KnotNativeCore \
  -emit-module-path $OUT/KnotNativeCore.swiftmodule -o $OUT/libKnotNativeCore.a $(echo $CORE)
plutil -create xml1 $OUT/entitlements.plist   # without an identity the Keychain refuses every call
plutil -insert application-identifier -string io.knot.native-ios.dev $OUT/entitlements.plist
xcrun --sdk iphonesimulator swiftc -sdk $SDK -target $TARGET -swift-version 6 -O -wmo -parse-as-library \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker $OUT/entitlements.plist \
  -module-name KnotNativeIOS -I $OUT -L $OUT -lKnotNativeCore \
  native-engine/ios/Sources/KnotNativeIOS/*.swift -o $APP/KnotNativeIOS

plutil -create xml1 $APP/Info.plist
plutil -insert CFBundleIdentifier -string io.knot.native-ios.dev $APP/Info.plist
plutil -insert CFBundleExecutable -string KnotNativeIOS $APP/Info.plist
plutil -insert CFBundleName -string Knot $APP/Info.plist
plutil -insert CFBundlePackageType -string APPL $APP/Info.plist
plutil -insert CFBundleShortVersionString -string 0.1 $APP/Info.plist
plutil -insert CFBundleVersion -string 1 $APP/Info.plist
plutil -insert MinimumOSVersion -string 18.0 $APP/Info.plist
plutil -insert UIDeviceFamily -json '[1,2]' $APP/Info.plist
plutil -insert UILaunchScreen -json '{}' $APP/Info.plist
plutil -insert UIApplicationSupportsIndirectInputEvents -bool true $APP/Info.plist
plutil -insert UISupportedInterfaceOrientations -json '["UIInterfaceOrientationPortrait","UIInterfaceOrientationPortraitUpsideDown","UIInterfaceOrientationLandscapeLeft","UIInterfaceOrientationLandscapeRight"]' $APP/Info.plist
plutil -insert NSLocalNetworkUsageDescription -string "같은 네트워크에 있는 내 컴퓨터에 연결해요." $APP/Info.plist
codesign -s - -f $APP

DEVICE="iPad Pro 13-inch (M5)"   # any iOS 18+ device from: xcrun simctl list devices
xcrun simctl boot "$DEVICE"; open -a Simulator
xcrun simctl install "$DEVICE" $APP
xcrun simctl launch "$DEVICE" io.knot.native-ios.dev
```

## iPhone and iPad

Create an iOS app project in Xcode **outside this repository** (minimum iOS 18, Swift 6 language mode):

1. Add a framework target named `KnotNativeCore` and add `native-engine/macos/Sources/KnotNativeCore` to it by reference, without `PairingCrypto.swift`.
2. Add `native-engine/ios/Sources/KnotNativeIOS` to the app target by reference, link the framework, and delete the template's own `App` file.
3. Copy the Info.plist keys above. Without `NSLocalNetworkUsageDescription` iOS blocks the connection; without `UIApplicationSupportsIndirectInputEvents` an iPad mouse or trackpad arrives as a finger.
4. Choose your own team and bundle identifier, then run.

## What works and what does not

- Connecting uses the long one-use code that a **Windows** host offers as its legacy method. A Mac host offers only the 8-digit number.
- The 8-digit number needs SPAKE2, so `native-engine/pairing` has to be built for `iphoneos` and `iphonesimulator` first. Hosts accept a saved device only from a session that began with a number, so the app cannot add a saved host yet. Trusted reconnect itself is implemented.
- On a cellular or Low Data connection the app asks a Windows host for 30 fps and 4 Mbps. Hosts accept 1080p as the smallest bound, so the picture stays 1080p. A Mac host does not take quality requests yet.
- No pinch zoom, audio, files or clipboard.
- Not tried on a real iPhone or iPad: touch feel, hardware keyboards, Korean typing on the soft keyboard, locking and returning, Wi-Fi to cellular.
