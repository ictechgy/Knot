# Knot for iPhone and iPad

Experimental iOS and iPadOS 18+ viewer for the Mac and Windows native hosts. Swift 6, no third-party code.

| File | Role |
|---|---|
| `IOSStreamConnection.swift` | One TCP or TLS connection with deadlines |
| `IOSPinnedTLSChannel.swift` | Pinned TLS, packet reader |
| `IOSHostDiscovery.swift` | Finds sharing hosts on the local network (UDP 48633) |
| `IOSEnrollmentClient.swift` | 8-digit number over SPAKE2 (TCP 48632), returns a sealed invitation |
| `IOSHostRegistrar.swift` | Saves a host on both sides, or on neither |
| `IOSVideoRenderer.swift` | H.264 into `AVSampleBufferDisplayLayer` |
| `IOSTrustedStore.swift` | Saved hosts in the Keychain, trusted reconnect (port 48635) |
| `IOSViewerModel.swift` | Session, input writer, network and lifecycle handling |
| `IOSPairingModel.swift` | Nearby hosts, address and number before there is a session |
| `IOSViewerEnvironment.swift` | Everything the model reaches outside itself |
| `IOSViewerMessages.swift` | Messages shown to the user |
| `IOSConnectSheet.swift` | The sheet for a new connection |
| `IOSTouchCanvas.swift` | Touch, pointer, wheel, hardware and soft keyboard |
| `IOSViewerApp.swift` | SwiftUI app |

## Sharing KnotNativeCore

The core has one copy, in `native-engine/macos/Sources/KnotNativeCore`. It is not copied here, and it is not linked with a symlink, because the source check rejects every symlink. Both folders go to the compiler directly: the core first as module `KnotNativeCore`, then the app against it. `native-engine/Package.swift` exists only for the checks below.

## Pairing library

The 8-digit number needs the pinned BoringSSL SPAKE2 library, built once per SDK. CMake 3.22+ is required: on `PATH`, in `KNOT_NATIVE_CMAKE`, or with `--cmake`.

```sh
python3 scripts/native_build/ios_pairing.py --sdk iphonesimulator --output /tmp/knot-ios-pairing/iphonesimulator
python3 scripts/native_build/ios_pairing.py --sdk iphoneos --output /tmp/knot-ios-pairing/iphoneos
```

Each directory gets `libKnotNativePairing.a`, `libcrypto.a` (arm64, iOS 18.0), the license text to ship with an app, and `ios-pairing.json` with their hashes. The script refuses links, directories it did not create, and anything in the repository outside `build/`.

## Simulator

From the repository root, after building the `iphonesimulator` library. Everything is written to `/tmp`; never build inside `native-engine/ios` or `native-engine/macos`.

```sh
OUT=/tmp/knot-ios; APP=$OUT/Knot.app; mkdir -p $APP
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path); TARGET=arm64-apple-ios18.0-simulator
PAIRING=/tmp/knot-ios-pairing/iphonesimulator

xcrun --sdk iphonesimulator swiftc -sdk $SDK -target $TARGET -swift-version 6 -O -wmo -parse-as-library -static \
  -I native-engine/macos/Sources/CKnotPairing -Xcc -Inative-engine/pairing/include \
  -emit-library -emit-module -module-name KnotNativeCore \
  -emit-module-path $OUT/KnotNativeCore.swiftmodule -o $OUT/libKnotNativeCore.a \
  native-engine/macos/Sources/KnotNativeCore/*.swift
plutil -create xml1 $OUT/entitlements.plist   # without an identity the Keychain refuses every call
plutil -insert application-identifier -string io.knot.native-ios.dev $OUT/entitlements.plist
xcrun --sdk iphonesimulator swiftc -sdk $SDK -target $TARGET -swift-version 6 -O -wmo -parse-as-library \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker $OUT/entitlements.plist \
  -I native-engine/macos/Sources/CKnotPairing -Xcc -Inative-engine/pairing/include \
  -module-name KnotNativeIOS -I $OUT -L $OUT -lKnotNativeCore -L $PAIRING -lKnotNativePairing -lcrypto -lc++ \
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

1. Add a framework target named `KnotNativeCore` and add `native-engine/macos/Sources/KnotNativeCore` to it by reference. Give both targets these build settings:
   - `SWIFT_INCLUDE_PATHS`: `<repository>/native-engine/macos/Sources/CKnotPairing`
   - `HEADER_SEARCH_PATHS`: `<repository>/native-engine/pairing/include`
   - `LIBRARY_SEARCH_PATHS[sdk=iphoneos*]`: `/tmp/knot-ios-pairing/iphoneos`, and the same for `iphonesimulator*`
   - `OTHER_LDFLAGS` of `KnotNativeCore`: `-lKnotNativePairing -lcrypto -lc++`
2. Add `native-engine/ios/Sources/KnotNativeIOS` to the app target by reference, link the framework, and delete the template's own `App` file.
3. Copy the Info.plist keys above. Without `NSLocalNetworkUsageDescription` iOS blocks the connection; without `UIApplicationSupportsIndirectInputEvents` an iPad mouse or trackpad arrives as a finger.
4. Choose your own team and bundle identifier, then run.

To check without signing that the device code links, repeat the two `swiftc` commands above with `--sdk iphoneos`, `TARGET=arm64-apple-ios18.0`, the `iphoneos` library and without the `-Xlinker` line.

Finding hosts sends a broadcast. On a real device iOS allows that only with Apple's `com.apple.developer.networking.multicast` entitlement, which is granted on request. Without it the nearby list stays empty; typing the computer's address works.

## Checks

The fast harness suite type-checks the core and every file here against the iOS 18 simulator SDK. `scripts/build_native_engine.py --platform macos` also runs `ios/Tests`: this viewer and the Mac host in one macOS process, over real discovery, SPAKE2, TLS and trusted-reconnect sockets on loopback, with a made-up screen, input receiver and Keychain. To run only those tests, point to the **macOS** pairing libraries of an earlier build and always pass an outside scratch path:

```sh
KNOT_NATIVE_PAIRING_LIBDIR=$PWD/build/native-engine/macos swift test --package-path native-engine \
  --scratch-path /tmp/knot-ios-checks --disable-index-store
```

## What works and what does not

- Connect with the 8-digit number that a Mac or Windows host shows: pick the computer from the list or type its private IPv4 address. Hosts do not announce a fingerprint, so the sheet cannot show one; the certificate arrives sealed with the number, and its fingerprint is shown while the host approves.
- "이 기기 등록" saves the host in the Keychain and this device on the host. Later connections, and a return from the background, need no number. If the Keychain refuses, the device is removed from the host again.
- The long one-use code of a **Windows** host still works as a fallback. It cannot register a device.
- On a cellular or Low Data connection the app asks a Windows host for 30 fps and 4 Mbps. Hosts accept 1080p as the smallest bound, so the picture stays 1080p. A Mac host does not take quality requests yet.
- No pinch zoom, audio, files or clipboard.
- Not tried on a real iPhone or iPad: finding hosts and the local network prompt, the real Keychain, touch feel, hardware keyboards, Korean typing on the soft keyboard, locking and returning, Wi-Fi to cellular.
