#ifndef KN_MEDIA_EXPORTS
#define KN_MEDIA_EXPORTS
#endif
#include "media_internal.h"
#include "kn_decoder.h"

namespace {
using Microsoft::WRL::ComPtr;

// CLSID_CMSH264DecoderMFT, without wmcodecdsp.h and its extra import library.
constexpr CLSID kH264Decoder = {0x62CE7E72, 0x4C71, 0x4D20, {0xB1, 0x5D, 0x45, 0x28, 0x31, 0xA8, 0x7D, 0x9D}};
constexpr LONGLONG kSecond = 10000000;
constexpr unsigned kMaxTypeChanges = 4;
constexpr size_t kMaxStamps = 64;

// Where the visible picture sits inside the decoder's own NV12 buffer. Coded
// sizes are macroblock aligned: 1080 visible lines arrive in 1088 coded ones.
struct Geometry {
    uint32_t stride = 0, codedHeight = 0, left = 0, top = 0, width = 0, height = 0;
    size_t Bytes() const { return static_cast<size_t>(stride) * codedHeight * 3U / 2U; }
};

uint32_t PictureBytes(uint32_t format, uint32_t width, uint32_t height) {
    return format == KN_DECODER_BGRA32 ? width * height * 4U : width * height * 3U / 2U;
}

void CopyNV12(const uint8_t* source, const Geometry& g, uint8_t* out) {
    const uint8_t* luma = source + static_cast<size_t>(g.top) * g.stride + g.left;
    for (uint32_t y = 0; y < g.height; ++y, out += g.width)
        std::memcpy(out, luma + static_cast<size_t>(y) * g.stride, g.width);
    const uint8_t* chroma = source + static_cast<size_t>(g.codedHeight + g.top / 2U) * g.stride + g.left;
    for (uint32_t y = 0; y < g.height / 2U; ++y, out += g.width)
        std::memcpy(out, chroma + static_cast<size_t>(y) * g.stride, g.width);
}

uint8_t Clamp8(int32_t value) { return static_cast<uint8_t>(value < 0 ? 0 : value > 255 ? 255 : value); }

// BT.709 limited range, the matrix the host encoder declares. 16.16 fixed point.
void ConvertBGRA(const uint8_t* source, const Geometry& g, uint8_t* out) {
    const uint8_t* luma = source + static_cast<size_t>(g.top) * g.stride + g.left;
    const uint8_t* chroma = source + static_cast<size_t>(g.codedHeight + g.top / 2U) * g.stride + g.left;
    for (uint32_t y = 0; y < g.height; ++y) {
        const uint8_t* lumaRow = luma + static_cast<size_t>(y) * g.stride;
        const uint8_t* chromaRow = chroma + static_cast<size_t>(y / 2U) * g.stride;
        for (uint32_t x = 0; x < g.width; x += 2U) {
            const int32_t u = chromaRow[x] - 128, v = chromaRow[x + 1U] - 128;
            const int32_t red = 117489 * v, green = -13975 * u - 34925 * v, blue = 138438 * u;
            for (uint32_t i = 0; i < 2U; ++i, out += 4) {
                const int32_t base = 76309 * (lumaRow[x + i] - 16) + 32768;
                out[0] = Clamp8((base + blue) / 65536); out[1] = Clamp8((base + green) / 65536);
                out[2] = Clamp8((base + red) / 65536); out[3] = 255;
            }
        }
    }
}

class Decoder {
public:
    HRESULT Start(const KnDecoderConfig& config);
    int32_t Submit(const uint8_t* data, uint32_t size, uint64_t timestamp);
    int32_t Receive(uint8_t* buffer, uint32_t capacity, KnDecoderFrame& frame);
    int32_t Flush();
    bool OwnedByCaller() const { return owner_ == GetCurrentThreadId(); }
private:
    HRESULT SelectOutput();
    HRESULT Pull(); // S_FALSE = the transform wants input
    HRESULT Take(IMFSample* sample);
    int32_t Fail(HRESULT hr) {
        return failure_ = hr == MF_E_INVALIDMEDIATYPE ? KN_DECODER_UNSUPPORTED : KN_DECODER_ERROR;
    }
    // Destruction order is transform, then runtime; COM outlives interfaces.
    knot::Runtime runtime_;
    ComPtr<IMFTransform> transform_;
    KnDecoderConfig config_{};
    DWORD owner_ = GetCurrentThreadId();
    DWORD inputId_ = 0, outputId_ = 0;
    Geometry geometry_;
    bool needKeyframe_ = true, havePicture_ = false;
    int32_t failure_ = 0;
    uint64_t submitted_ = 0, pictureTimestamp_ = 0;
    struct Stamp { LONGLONG sampleTime; uint64_t captureMicros; };
    std::deque<Stamp> stamps_;
    std::vector<uint8_t> unit_;
    ComPtr<IMFMediaBuffer> picture_;
};

HRESULT Decoder::Start(const KnDecoderConfig& config) {
    config_ = config;
    HRESULT hr = runtime_.Start();
    if (FAILED(hr)) return hr;
    hr = CoCreateInstance(kH264Decoder, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&transform_));
    if (FAILED(hr)) return hr;
    hr = transform_->GetStreamIDs(1, &inputId_, 1, &outputId_);
    if (hr == E_NOTIMPL) { inputId_ = outputId_ = 0; hr = S_OK; }
    if (FAILED(hr)) return hr;
    // Neither host reorders pictures. Without this the decoder may hold several
    // of them back; an older Windows that refuses it only adds that delay.
    ComPtr<IMFAttributes> attributes;
    if (SUCCEEDED(transform_->GetAttributes(&attributes)) && attributes) attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
    ComPtr<IMFMediaType> input;
    hr = MFCreateMediaType(&input);
    if (FAILED(hr)) return hr;
    input->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    input->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    input->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(input.Get(), MF_MT_FRAME_SIZE, config.width, config.height);
    MFSetAttributeRatio(input.Get(), MF_MT_FRAME_RATE, config.fps, 1);
    MFSetAttributeRatio(input.Get(), MF_MT_PIXEL_ASPECT_RATIO, 1, 1);
    hr = transform_->SetInputType(inputId_, input.Get(), 0);
    if (FAILED(hr)) return hr;
    hr = SelectOutput();
    if (FAILED(hr)) return hr;
    hr = transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    if (FAILED(hr)) return hr;
    return transform_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
}

HRESULT Decoder::SelectOutput() {
    for (DWORD index = 0; index < 32; ++index) {
        ComPtr<IMFMediaType> type;
        HRESULT hr = transform_->GetOutputAvailableType(outputId_, index, &type);
        if (FAILED(hr)) return MF_E_INVALIDMEDIATYPE;
        GUID subtype{};
        if (FAILED(type->GetGUID(MF_MT_SUBTYPE, &subtype)) || subtype != MFVideoFormat_NV12) continue;
        UINT32 codedWidth = 0, codedHeight = 0;
        hr = MFGetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, &codedWidth, &codedHeight);
        // Coded sizes may round up to whole macroblocks past the largest picture.
        if (FAILED(hr) || codedWidth < 16 || codedHeight < 16 || codedWidth > knot::MaxVideoWidth + 64U ||
            codedHeight > knot::MaxVideoHeight + 64U || (codedHeight & 1U) != 0) return MF_E_INVALIDMEDIATYPE;
        Geometry next;
        next.stride = codedWidth; next.codedHeight = codedHeight; next.width = codedWidth; next.height = codedHeight;
        UINT32 stride = 0;
        if (SUCCEEDED(type->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride))) next.stride = stride;
        // A bottom-up picture arrives here as a huge unsigned stride and is refused.
        if (next.stride < codedWidth || next.stride > 8192U) return MF_E_INVALIDMEDIATYPE;
        MFVideoArea area{};
        if (SUCCEEDED(type->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, reinterpret_cast<UINT8*>(&area), sizeof(area), nullptr))) {
            if (area.OffsetX.value < 0 || area.OffsetY.value < 0 || area.Area.cx < 1 || area.Area.cy < 1) return MF_E_INVALIDMEDIATYPE;
            next.left = static_cast<uint32_t>(area.OffsetX.value); next.top = static_cast<uint32_t>(area.OffsetY.value);
            next.width = static_cast<uint32_t>(area.Area.cx); next.height = static_cast<uint32_t>(area.Area.cy);
        }
        if ((next.left & 1U) != 0 || (next.top & 1U) != 0 || next.width > codedWidth || next.left > codedWidth - next.width ||
            next.height > codedHeight || next.top > codedHeight - next.height) return MF_E_INVALIDMEDIATYPE;
        hr = transform_->SetOutputType(outputId_, type.Get(), 0);
        if (FAILED(hr)) return hr;
        geometry_ = next;
        return S_OK;
    }
    return MF_E_INVALIDMEDIATYPE;
}

int32_t Decoder::Submit(const uint8_t* data, uint32_t size, uint64_t timestamp) {
    if (failure_ != 0) return failure_;
    if (havePicture_) return KN_DECODER_OUTPUT_PENDING;
    unit_.assign(data, data + size);
    bool idr = false, sps = false, pps = false, hasSlice = false;
    if (!knot::AnalyzeH264(unit_, idr, sps, pps, nullptr, &hasSlice) || !hasSlice ||
        (idr && (!sps || !pps)) || (needKeyframe_ && !idr)) return KN_DECODER_INVALID_STREAM;
    ComPtr<IMFSample> sample;
    ComPtr<IMFMediaBuffer> buffer;
    HRESULT hr = MFCreateMemoryBuffer(size, &buffer);
    if (FAILED(hr)) return Fail(hr);
    BYTE* target = nullptr;
    hr = buffer->Lock(&target, nullptr, nullptr);
    if (FAILED(hr)) return Fail(hr);
    std::memcpy(target, unit_.data(), size);
    hr = buffer->Unlock();
    if (SUCCEEDED(hr)) hr = buffer->SetCurrentLength(size);
    if (SUCCEEDED(hr)) hr = MFCreateSample(&sample);
    if (SUCCEEDED(hr)) hr = sample->AddBuffer(buffer.Get());
    // Capture times may repeat, so the transform sees its own strict timeline.
    const LONGLONG time = static_cast<LONGLONG>(submitted_) * kSecond / config_.fps;
    if (SUCCEEDED(hr)) hr = sample->SetSampleTime(time);
    if (SUCCEEDED(hr)) hr = sample->SetSampleDuration(kSecond / config_.fps);
    if (FAILED(hr)) return Fail(hr);
    hr = transform_->ProcessInput(inputId_, sample.Get(), 0);
    if (hr == MF_E_NOTACCEPTING) return KN_DECODER_OUTPUT_PENDING;
    if (FAILED(hr)) return Fail(hr);
    if (stamps_.size() == kMaxStamps) stamps_.pop_front();
    stamps_.push_back({time, timestamp});
    ++submitted_; needKeyframe_ = false;
    return KN_DECODER_OK;
}

HRESULT Decoder::Pull() {
    for (unsigned changes = 0; changes <= kMaxTypeChanges; ++changes) {
        MFT_OUTPUT_STREAM_INFO info{};
        HRESULT hr = transform_->GetOutputStreamInfo(outputId_, &info);
        if (FAILED(hr)) return hr;
        ComPtr<IMFSample> owned;
        if ((info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) == 0) {
            // Two 4K NV12 pictures, the same finite budget the encoder allows.
            if (info.cbSize > knot::MaxVideoPixels * 3U || info.cbAlignment > 65536U ||
                (info.cbAlignment != 0 && (info.cbAlignment & (info.cbAlignment - 1U)) != 0)) return E_FAIL;
            const DWORD size = std::max<DWORD>(info.cbSize, static_cast<DWORD>(geometry_.Bytes()));
            ComPtr<IMFMediaBuffer> buffer;
            hr = MFCreateSample(&owned);
            if (SUCCEEDED(hr)) hr = MFCreateAlignedMemoryBuffer(size, info.cbAlignment == 0 ? 0 : info.cbAlignment - 1U, &buffer);
            if (SUCCEEDED(hr)) hr = owned->AddBuffer(buffer.Get());
            if (FAILED(hr)) return hr;
        }
        MFT_OUTPUT_DATA_BUFFER result{};
        result.dwStreamID = outputId_; result.pSample = owned.Get();
        DWORD status = 0;
        hr = transform_->ProcessOutput(0, 1, &result, &status);
        if (result.pEvents) result.pEvents->Release();
        ComPtr<IMFSample> supplied;
        if (result.pSample && result.pSample != owned.Get()) supplied.Attach(result.pSample);
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT) return S_FALSE;
        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            hr = SelectOutput();
            if (FAILED(hr)) return hr;
            continue;
        }
        if (FAILED(hr)) return hr;
        return Take(supplied ? supplied.Get() : owned.Get());
    }
    return E_FAIL;
}

HRESULT Decoder::Take(IMFSample* sample) {
    if (!sample) return E_FAIL;
    // The stream's own SPS decides the picture size. It may shrink inside the
    // negotiated bounds; a larger one is not what Ready announced.
    if (!knot::ValidVideoDimensions(geometry_.width, geometry_.height) ||
        geometry_.width > config_.width || geometry_.height > config_.height) return MF_E_INVALIDMEDIATYPE;
    LONGLONG time = 0;
    HRESULT hr = sample->GetSampleTime(&time);
    if (FAILED(hr)) return hr;
    // Pictures the decoder concealed or dropped leave older stamps behind.
    while (!stamps_.empty() && stamps_.front().sampleTime <= time) {
        pictureTimestamp_ = stamps_.front().captureMicros;
        stamps_.pop_front();
    }
    hr = sample->ConvertToContiguousBuffer(&picture_);
    if (FAILED(hr)) return hr;
    havePicture_ = true;
    return S_OK;
}

int32_t Decoder::Receive(uint8_t* buffer, uint32_t capacity, KnDecoderFrame& frame) {
    if (failure_ != 0) return failure_;
    if (!havePicture_) {
        const HRESULT hr = Pull();
        if (FAILED(hr)) return Fail(hr);
        if (hr == S_FALSE) return KN_DECODER_NEED_INPUT;
    }
    frame.width = geometry_.width; frame.height = geometry_.height; frame.format = config_.format;
    frame.stride = config_.format == KN_DECODER_BGRA32 ? geometry_.width * 4U : geometry_.width;
    frame.bytes = PictureBytes(config_.format, geometry_.width, geometry_.height);
    frame.timestampMicros = pictureTimestamp_;
    if (!buffer || capacity < frame.bytes) return KN_DECODER_BUFFER_TOO_SMALL;
    BYTE* source = nullptr;
    DWORD length = 0;
    HRESULT hr = picture_->Lock(&source, nullptr, &length);
    if (FAILED(hr)) return Fail(hr);
    const bool complete = length >= geometry_.Bytes();
    if (complete && config_.format == KN_DECODER_BGRA32) ConvertBGRA(source, geometry_, buffer);
    else if (complete) CopyNV12(source, geometry_, buffer);
    hr = picture_->Unlock();
    picture_.Reset(); havePicture_ = false;
    if (FAILED(hr) || !complete) return Fail(E_FAIL);
    return KN_DECODER_OK;
}

int32_t Decoder::Flush() {
    if (failure_ != 0) return failure_;
    const HRESULT hr = transform_->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
    if (FAILED(hr)) return Fail(hr);
    picture_.Reset(); havePicture_ = false; stamps_.clear(); needKeyframe_ = true;
    return KN_DECODER_OK;
}
} // namespace

extern "C" KN_MEDIA_API void* KN_MEDIA_CALL kn_decoder_create(const KnDecoderConfig* config, int32_t* error) {
    if (error) *error = KN_DECODER_INVALID_ARGUMENT;
    if (!config || !error || !knot::ValidVideoDimensions(config->width, config->height) || config->fps < 1 || config->fps > 60 ||
        (config->format != KN_DECODER_NV12 && config->format != KN_DECODER_BGRA32)) return nullptr;
    *error = KN_DECODER_ERROR;
    try {
        auto decoder = std::make_unique<Decoder>();
        const HRESULT hr = decoder->Start(*config);
        if (FAILED(hr)) {
            // N editions of Windows ship without this component.
            if (hr == REGDB_E_CLASSNOTREG || hr == MF_E_INVALIDMEDIATYPE) *error = KN_DECODER_UNSUPPORTED;
            return nullptr;
        }
        *error = KN_DECODER_OK;
        return decoder.release();
    } catch (...) { return nullptr; }
}

extern "C" KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_submit(void* decoder, const uint8_t* accessUnit,
    uint32_t size, uint64_t timestampMicros) {
    auto* owned = static_cast<Decoder*>(decoder);
    if (!owned || !owned->OwnedByCaller() || !accessUnit || size == 0 || size > knot::kMaxAccessUnit) return KN_DECODER_INVALID_ARGUMENT;
    try { return owned->Submit(accessUnit, size, timestampMicros); } catch (...) { return KN_DECODER_ERROR; }
}

extern "C" KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_receive(void* decoder, uint8_t* buffer,
    uint32_t capacity, KnDecoderFrame* frame) {
    if (frame) *frame = {};
    auto* owned = static_cast<Decoder*>(decoder);
    if (!owned || !owned->OwnedByCaller() || !frame) return KN_DECODER_INVALID_ARGUMENT;
    try { return owned->Receive(buffer, capacity, *frame); } catch (...) { return KN_DECODER_ERROR; }
}

extern "C" KN_MEDIA_API int32_t KN_MEDIA_CALL kn_decoder_flush(void* decoder) {
    auto* owned = static_cast<Decoder*>(decoder);
    if (!owned || !owned->OwnedByCaller()) return KN_DECODER_INVALID_ARGUMENT;
    return owned->Flush();
}

extern "C" KN_MEDIA_API void KN_MEDIA_CALL kn_decoder_close(void* decoder) {
    auto* owned = static_cast<Decoder*>(decoder);
    if (owned && owned->OwnedByCaller()) delete owned;
}
