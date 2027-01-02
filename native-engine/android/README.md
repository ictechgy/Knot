# Knot for Android

A viewer for Mac and Windows hosts: 8-digit pairing or a Windows host's long code, H.264 on a `SurfaceView`, trackpad and direct touch, hardware and soft keyboards, and a reconnect without a number for saved hosts. Spec card: [NE-ANDROID-01](../../docs/specs/NE-ANDROID-01.md).

| Module | What it holds | May use Android |
| --- | --- | --- |
| `:core` | Wire protocol, strict JSON, input, touch, routes, lifecycle policy, pinned TLS, trusted reconnect, enrollment and `AndroidViewerSession` | No; the harness refuses `android.*` and `androidx.*` |
| `:pairing-jni` | `NativePairingSession` over `native-engine/pairing` (static BoringSSL, `OPENSSL_NO_ASM=ON`) | NDK only |
| `:media` | `MediaCodecVideoDecoder` and the keystore-sealed `EncryptedHostStore` | Yes |
| `:app` | Jetpack Compose screens and the activity | Yes |

## Build and test

Needs JDK 17, Gradle 8.11.1, Android SDK 35 with build-tools 35.0.0, NDK 27.3.13750724 and CMake 3.22.1, with `JAVA_HOME` and `ANDROID_HOME` set. There is no Gradle wrapper, because this repository holds no binary `.jar`; the `android-build-and-test` job checks Gradle's SHA-256 instead. All output goes to `build/native-engine/android` at the top of the repository: the source snapshot hashes every file under `native-engine`.

```sh
# From the top of the repository: SPAKE2 for this computer's JVM, which :pairing-jni:test loads.
cmake -S native-engine/android/pairing-jni/src/main/cpp -B build/native-engine/android/host-jni -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build build/native-engine/android/host-jni --target knot_pairing_jni
cd native-engine/android
gradle :core:test :pairing-jni:test :media:testDebugUnitTest :app:assembleDebug
```

Tests use loopback sockets on ports the system picks, throwaway `keytool` certificates and made-up numbers. They never use a Knot port, a device or saved data.

## What only a real device can show

Hardware decoding and its latency, the real keystore, discovery over Wi-Fi, rotation and background return, IMEs and hardware keyboards. Passing tests say nothing about these.

Known limits: 64-bit devices with Android 8.0 or later; no sound, files, clipboard or pinch zoom; the debug APK is not signed for release. Android's TLS library leaves out the SNI name `knot-native` (seen on an API 37 emulator; the name has no dot); hosts have one identity and the viewer checks the certificate itself, so nothing depends on it.
