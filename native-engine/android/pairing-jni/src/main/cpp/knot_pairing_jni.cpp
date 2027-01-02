// SPDX-License-Identifier: GPL-3.0-only
// JNI bridge to the SPAKE2 C ABI in native-engine/pairing. It has no cryptography and no
// state of its own: NativePairingSession.kt serializes the calls and owns the handle.
#include <jni.h>

#include <array>
#include <cstddef>
#include <cstdint>

#include "knot_pairing.h"

namespace {

constexpr jsize kPasswordBytes = 8;
constexpr jsize kSlotBytes = 16;
constexpr jsize kMessageBytes = 32;
constexpr jsize kSealOverhead = 28;
constexpr jsize kConfirmLimit = 484;
constexpr jsize kOfferLimit = 3072;

/// Fixed storage that is wiped on every way out, because it may hold a password or a token.
template <std::size_t Size>
class Secret {
public:
    Secret() = default;
    Secret(const Secret&) = delete;
    Secret& operator=(const Secret&) = delete;
    ~Secret() {
        volatile std::uint8_t* bytes = bytes_.data();
        for (std::size_t index = 0; index < Size; ++index) bytes[index] = 0;
    }

    /// False, with nothing copied, for null or any other length than `length`.
    bool read(JNIEnv* env, jbyteArray source, jsize length) {
        if (source == nullptr || length < 0 || static_cast<std::size_t>(length) > Size) return false;
        if (env->GetArrayLength(source) != length) return false;
        env->GetByteArrayRegion(source, 0, length, reinterpret_cast<jbyte*>(bytes_.data()));
        return env->ExceptionCheck() == JNI_FALSE;
    }
    bool write(JNIEnv* env, jbyteArray target, jsize length) const {
        env->SetByteArrayRegion(target, 0, length, reinterpret_cast<const jbyte*>(bytes_.data()));
        return env->ExceptionCheck() == JNI_FALSE;
    }
    std::uint8_t* data() { return bytes_.data(); }

private:
    std::array<std::uint8_t, Size> bytes_{};
};

using Sealed = Secret<static_cast<std::size_t>(kOfferLimit + kSealOverhead)>;

KnPairContext* context(jlong handle) {
    return reinterpret_cast<KnPairContext*>(static_cast<std::intptr_t>(handle));
}

jsize plaintext_limit(jint kind) {
    if (kind == KN_PAIR_CONFIRM) return kConfirmLimit;
    return kind == KN_PAIR_OFFER ? kOfferLimit : 0;
}

/// Seals or opens `input` into `output`, which the caller sized exactly.
jint crypt(JNIEnv* env, jlong handle, bool seals, jint kind, jbyteArray input, jbyteArray output) {
    if (handle == 0 || input == nullptr || output == nullptr) return KN_PAIR_INVALID;
    const jsize limit = plaintext_limit(kind);
    const jsize length = env->GetArrayLength(input);
    const jsize plain = seals ? length : length - kSealOverhead;
    if (plain < 1 || plain > limit) return KN_PAIR_INVALID;
    const jsize expected = seals ? length + kSealOverhead : plain;
    if (env->GetArrayLength(output) != expected) return KN_PAIR_CAPACITY;

    Sealed from;
    Sealed to;
    if (!from.read(env, input, length)) return KN_PAIR_INVALID;
    std::uint32_t written = 0;
    const auto operation = seals ? kn_pair_seal : kn_pair_open;
    const std::int32_t status = operation(context(handle), static_cast<std::uint8_t>(kind), from.data(),
        static_cast<std::uint32_t>(length), to.data(), static_cast<std::uint32_t>(expected), &written);
    if (status != KN_PAIR_OK) return status;
    if (written != static_cast<std::uint32_t>(expected)) return KN_PAIR_INVALID;
    return to.write(env, output, expected) ? KN_PAIR_OK : KN_PAIR_INVALID;
}

}  // namespace

extern "C" {

JNIEXPORT jint JNICALL Java_io_knot_viewer_pairing_PairingLibrary_abiVersion(JNIEnv*, jobject) {
    return static_cast<jint>(kn_pair_abi_version());
}

/// Zero when the input is not a password and a slot, or the context could not be made.
JNIEXPORT jlong JNICALL Java_io_knot_viewer_pairing_PairingLibrary_create(
    JNIEnv* env, jobject, jboolean is_server, jbyteArray password, jbyteArray slot) {
    Secret<static_cast<std::size_t>(kPasswordBytes)> code;
    Secret<static_cast<std::size_t>(kSlotBytes)> id;
    if (!code.read(env, password, kPasswordBytes) || !id.read(env, slot, kSlotBytes)) return 0;
    KnPairContext* created = kn_pair_create(is_server == JNI_TRUE ? KN_PAIR_SERVER : KN_PAIR_CLIENT,
        code.data(), static_cast<std::uint32_t>(kPasswordBytes), id.data(), static_cast<std::uint32_t>(kSlotBytes));
    return static_cast<jlong>(reinterpret_cast<std::intptr_t>(created));
}

JNIEXPORT jint JNICALL Java_io_knot_viewer_pairing_PairingLibrary_message(
    JNIEnv* env, jobject, jlong handle, jbyteArray output) {
    if (handle == 0 || output == nullptr) return KN_PAIR_INVALID;
    if (env->GetArrayLength(output) != kMessageBytes) return KN_PAIR_CAPACITY;
    Secret<static_cast<std::size_t>(kMessageBytes)> message;
    std::uint32_t written = 0;
    const std::int32_t status =
        kn_pair_message(context(handle), message.data(), static_cast<std::uint32_t>(kMessageBytes), &written);
    if (status != KN_PAIR_OK) return status;
    if (written != static_cast<std::uint32_t>(kMessageBytes)) return KN_PAIR_INVALID;
    return message.write(env, output, kMessageBytes) ? KN_PAIR_OK : KN_PAIR_INVALID;
}

JNIEXPORT jint JNICALL Java_io_knot_viewer_pairing_PairingLibrary_process(
    JNIEnv* env, jobject, jlong handle, jbyteArray peer) {
    Secret<static_cast<std::size_t>(kMessageBytes)> message;
    if (handle == 0 || !message.read(env, peer, kMessageBytes)) return KN_PAIR_INVALID;
    return kn_pair_process(context(handle), message.data(), static_cast<std::uint32_t>(kMessageBytes));
}

JNIEXPORT jint JNICALL Java_io_knot_viewer_pairing_PairingLibrary_seal(
    JNIEnv* env, jobject, jlong handle, jint kind, jbyteArray plaintext, jbyteArray output) {
    return crypt(env, handle, true, kind, plaintext, output);
}

JNIEXPORT jint JNICALL Java_io_knot_viewer_pairing_PairingLibrary_open(
    JNIEnv* env, jobject, jlong handle, jint kind, jbyteArray sealed, jbyteArray output) {
    return crypt(env, handle, false, kind, sealed, output);
}

/// Wipes and frees the context. The caller forgets the handle first.
JNIEXPORT void JNICALL Java_io_knot_viewer_pairing_PairingLibrary_close(JNIEnv*, jobject, jlong handle) {
    if (handle != 0) kn_pair_close(context(handle));
}

}  // extern "C"
