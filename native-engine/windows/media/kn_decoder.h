#pragma once
#include "kn_media.h"

#ifdef __cplusplus
extern "C" {
#endif

enum KnDecoderFormat { KN_DECODER_NV12 = 0, KN_DECODER_BGRA32 = 1 };

#pragma pack(push, 4)
typedef struct KnDecoderConfig {
    // The largest picture the stream may carry, normally the size in Ready.
    uint32_t width, height, fps;
    uint32_t format; // KnDecoderFormat
} KnDecoderConfig;
typedef struct KnDecoderFrame {
    // Visible picture, top-down and tightly packed: stride is width bytes for
    // NV12 (the interleaved half-height UV plane follows) or width * 4 for BGRA.
    uint32_t width, height, stride, format;
    uint32_t bytes; // Exact bytes this picture needs.
    uint64_t timestampMicros; // The value submitted with this picture's AU.
} KnDecoderFrame;
#pragma pack(pop)

enum KnDecoderStatus {
    KN_DECODER_OK = 0, // submit: accepted. receive: one picture was written.
    KN_DECODER_NEED_INPUT = 1, // receive: nothing to return until the next AU.
    KN_DECODER_OUTPUT_PENDING = 2, // submit: not accepted, receive first.
    KN_DECODER_BUFFER_TOO_SMALL = 3, // receive: picture kept, see frame->bytes.
    KN_DECODER_ERROR = -1, KN_DECODER_UNSUPPORTED = -2,
    KN_DECODER_INVALID_STREAM = -3, // submit: refused, decoder state unchanged.
    KN_DECODER_INVALID_ARGUMENT = -5
};

// All functions must be called on the SAME dedicated MTA thread. create owns
// balanced COM/MF startup and uses the Windows software H.264 decoder.
KN_MEDIA_API void* KN_MEDIA_CALL kn_decoder_create(const KnDecoderConfig* config, int32_t* error);
// One complete AnnexB access unit, <=4,194,287 bytes. The first one, and the
// first one after flush, must be an IDR that carries its SPS and PPS.
KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_submit(void* decoder, const uint8_t* accessUnit,
    uint32_t size, uint64_t timestampMicros);
// Call until it returns KN_DECODER_NEED_INPUT. No picture is ever truncated.
// KN_DECODER_ERROR and KN_DECODER_UNSUPPORTED are final; close the decoder.
KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_receive(void* decoder, uint8_t* buffer,
    uint32_t capacity, KnDecoderFrame* frame);
// Discards every undelivered picture and waits for the next IDR.
KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_flush(void* decoder);
// null is allowed. Wrong-thread close is rejected (caller must close correctly).
KN_MEDIA_API void KN_MEDIA_CALL kn_decoder_close(void* decoder);

#ifdef __cplusplus
}
static_assert(sizeof(KnDecoderConfig) == 16, "Decoder config ABI");
static_assert(sizeof(KnDecoderFrame) == 28, "Decoder frame ABI");
#endif
