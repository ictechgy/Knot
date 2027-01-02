// Separate executable. NEVER links the desktop capture or DLL entry points.
// Explicit --software selects the real inbox software MFT for headless CI.
// decoder.cpp is compiled into this executable, so its API is not imported.
#define KN_MEDIA_EXPORTS
#include "media_internal.h"
#include "kn_decoder.h"
#include <cmath>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <string>
#include <thread>

namespace {
bool ParserChecks() {
    std::vector<uint8_t> out;
    const uint8_t lengthPrefixed[]{0, 0, 0, 2, 0x65, 0x80};
    const uint8_t truncated[]{0, 0, 0, 9, 0x65};
    const uint8_t emptyNal[]{0, 0, 0, 1};
    const uint8_t forbidden[]{0, 0, 1, 0xE5, 0x80};
    if (!knot::NormalizeH264(lengthPrefixed, sizeof(lengthPrefixed), out)) return false;
    bool idr = false, sps = false, pps = false;
    if (!knot::AnalyzeH264(out, idr, sps, pps, nullptr) || !idr || sps || pps) return false;
    if (knot::NormalizeH264(truncated, sizeof(truncated), out) ||
        knot::NormalizeH264(emptyNal, sizeof(emptyNal), out) ||
        knot::NormalizeH264(forbidden, sizeof(forbidden), out)) return false;
    const uint8_t avcc[]{1, 66, 0, 30, 0xFF, 0xE1, 0, 2, 0x67, 0x80, 1, 0, 2, 0x68, 0x80};
    return knot::SequenceHeaderH264(avcc, sizeof(avcc), out) &&
        knot::AnalyzeH264(out, idr, sps, pps, nullptr) && !idr && sps && pps;
}
void Pixels(std::vector<uint8_t>& pixels, const KnMediaConfig& config, uint32_t frame) {
    const size_t lumaSize = static_cast<size_t>(config.width) * config.height;
    pixels.resize(lumaSize * 3U / 2U);
    for (uint32_t y = 0; y < config.height; ++y) {
        for (uint32_t x = 0; x < config.width; ++x) {
            // Fresh moving ramp + bright square: all pixels synthesized in RAM.
            const bool square = x >= (frame * 3U) % 240U && x < (frame * 3U) % 240U + 48U && y >= 40U && y < 88U;
            pixels[static_cast<size_t>(y) * config.width + x] = static_cast<uint8_t>(square ? 220U :
                16U + ((x + y + frame * 2U) % 180U));
        }
    }
    for (size_t i = lumaSize; i < pixels.size(); i += 2) {
        pixels[i] = static_cast<uint8_t>(96U + frame % 48U);
        pixels[i + 1] = static_cast<uint8_t>(160U - frame % 48U);
    }
}
struct Entry { uint64_t offset; uint32_t length; bool idr; uint64_t timestamp; uint32_t epoch; std::vector<uint8_t> bytes; };
struct Segment {
    KnMediaConfig config{};
    uint32_t epoch = 0, frames = 0, firstSequence = 0, peakInFlight = 0, drainInFlight = 0;
    uint32_t peakScratch = 0;
};

HRESULT EmptyDrainCheck(knot::Encoder& encoder, const KnMediaConfig& config) {
    HRESULT hr = encoder.Start(config, true);
    if (FAILED(hr)) return hr;
    hr = encoder.Drain();
    if (FAILED(hr)) return hr;
    const auto deadline = knot::Clock::now() + std::chrono::seconds(2);
    while (!encoder.DrainComplete() && knot::Clock::now() < deadline) {
        hr = encoder.Poll();
        if (FAILED(hr)) return hr;
        knot::AccessUnit unit;
        if (encoder.Receive(unit) != S_FALSE || !unit.bytes.empty()) return E_UNEXPECTED;
    }
    return encoder.DrainComplete() && encoder.InFlight() == 0 && !encoder.CanSubmit() ? S_OK : E_FAIL;
}

// Uses the real MFT with fresh RAM pixels, never the desktop capture or DLL.
// Deliberately begin draining with accepted work still in flight, then require
// the terminal codec signal as well as every submitted AU before restarting.
HRESULT EncodeSegment(knot::Encoder& encoder, const KnMediaConfig& config, bool software,
    uint32_t frames, uint32_t epoch, uint64_t captureBase, std::ofstream& video,
    std::vector<Entry>& entries, Segment& segment) {
    HRESULT hr = encoder.Start(config, software);
    if (FAILED(hr)) return hr;
    if (encoder.Hardware() == software || encoder.Draining() || encoder.DrainComplete() ||
        encoder.InFlight() != 0) return E_UNEXPECTED;
    segment.config = config; segment.epoch = epoch; segment.frames = frames;
    segment.firstSequence = static_cast<uint32_t>(entries.size()) + 1;
    const size_t firstEntry = entries.size();
    uint32_t submitted = 0;
    uint64_t offset = entries.empty() ? 0 : entries.back().offset + entries.back().length;
    std::vector<uint8_t> pixels;
    const auto deadline = knot::Clock::now() + std::chrono::seconds(30);
    while (!encoder.DrainComplete() && knot::Clock::now() < deadline) {
        hr = encoder.Poll();
        if (FAILED(hr)) return hr;
        knot::AccessUnit unit;
        hr = encoder.Receive(unit);
        if (FAILED(hr)) return hr;
        if (hr == S_OK && !unit.bytes.empty()) {
            bool idr = false, sps = false, pps = false, hasSlice = false;
            const size_t received = entries.size() - firstEntry;
            if (received >= frames || !knot::AnalyzeH264(unit.bytes, idr, sps, pps, nullptr, &hasSlice) ||
                !hasSlice || (idr && (!sps || !pps)) || (received == 0 && (!idr || !sps || !pps)) ||
                unit.timestamp != captureBase + received * 1000000ULL / config.fps ||
                (!entries.empty() && unit.timestamp <= entries.back().timestamp)) return MF_E_INVALIDMEDIATYPE;
            video.write(reinterpret_cast<const char*>(unit.bytes.data()), static_cast<std::streamsize>(unit.bytes.size()));
            if (!video) return E_FAIL;
            entries.push_back({offset, static_cast<uint32_t>(unit.bytes.size()), idr, unit.timestamp, epoch, unit.bytes});
            offset += unit.bytes.size();
        }
        if (submitted < frames && encoder.CanSubmit()) {
            Pixels(pixels, config, submitted);
            const uint64_t presentationMicros = static_cast<uint64_t>(submitted) * 1000000ULL / config.fps;
            hr = encoder.Submit(pixels, captureBase + presentationMicros, presentationMicros);
            if (FAILED(hr) && hr != MF_E_NOTACCEPTING) return hr;
            if (SUCCEEDED(hr)) {
                ++submitted;
                segment.peakInFlight = std::max(segment.peakInFlight, encoder.InFlight());
                if (segment.peakInFlight > knot::Encoder::Capacity) return E_UNEXPECTED;
            }
        }
        if (submitted == frames && !encoder.Draining()) {
            segment.drainInFlight = encoder.InFlight();
            if (segment.drainInFlight == 0) return E_UNEXPECTED;
            hr = encoder.Drain();
            if (FAILED(hr)) return hr;
            if (!encoder.Draining() || encoder.CanSubmit() || encoder.DrainComplete() ||
                encoder.Submit(pixels, captureBase + 10000000ULL, 10000000ULL) != MF_E_NOTACCEPTING ||
                SUCCEEDED(encoder.SetBitrate(config.bitrate)) || encoder.Drain() != S_OK) return E_UNEXPECTED;
        }
        if (!encoder.DrainComplete()) Sleep(1);
    }
    segment.peakScratch = encoder.PeakOutputScratch();
    if (!encoder.DrainComplete() || encoder.InFlight() != 0 || entries.size() - firstEntry != frames ||
        encoder.CanSubmit() || encoder.Drain() != S_OK) return E_FAIL;
    knot::AccessUnit extra;
    hr = encoder.Poll();
    if (FAILED(hr)) return hr;
    if (encoder.Receive(extra) != S_FALSE || !extra.bytes.empty() || !encoder.DrainComplete()) return E_UNEXPECTED;
    return S_OK;
}

// The BGRA a correct decoder must return for one synthetic 4:2:0 sample,
// computed from the BT.709 definition rather than from the decoder's own table.
void ExpectedBGR(double luma, double cb, double cr, double (&bgr)[3]) {
    const double y = (luma - 16.0) * 255.0 / 219.0, u = (cb - 128.0) * 255.0 / 224.0, v = (cr - 128.0) * 255.0 / 224.0;
    const double raw[3]{ y + 1.8556 * u, y - 0.1873 * u - 0.4681 * v, y + 1.5748 * v };
    for (int i = 0; i < 3; ++i) bgr[i] = std::min(255.0, std::max(0.0, raw[i]));
}

// Lossy video never matches exactly, so this compares against the source picture:
// the whole picture, the flat bright square, and where that square was found.
bool PictureMatches(const uint8_t* bgra, const KnMediaConfig& config, uint32_t frame, std::string& reason) {
    constexpr uint32_t Side = 48, Top = 40, Inset = 4;
    std::vector<uint8_t> source;
    Pixels(source, config, frame);
    const double cb = 96.0 + frame % 48U, cr = 160.0 - frame % 48U;
    const uint32_t left = (frame * 3U) % 240U;
    double total = 0, square[3]{}, expected[3]{};
    std::vector<double> columns(config.width, 0);
    for (uint32_t y = 0; y < config.height; ++y) {
        for (uint32_t x = 0; x < config.width; ++x) {
            const size_t index = static_cast<size_t>(y) * config.width + x;
            const uint8_t* pixel = bgra + index * 4U;
            if (pixel[3] != 255) { reason = "alpha"; return false; }
            ExpectedBGR(source[index], cb, cr, expected);
            for (int i = 0; i < 3; ++i) total += std::abs(pixel[i] - expected[i]);
            if (y < Top + Inset || y >= Top + Side - Inset) continue;
            columns[x] += pixel[1];
            if (x >= left + Inset && x < left + Side - Inset) for (int i = 0; i < 3; ++i) square[i] += pixel[i];
        }
    }
    const double mean = total / (3.0 * config.width * config.height);
    if (mean > 12.0) { reason = "mean error " + std::to_string(mean); return false; }
    constexpr double Interior = (Side - 2.0 * Inset) * (Side - 2.0 * Inset);
    ExpectedBGR(220, cb, cr, expected);
    for (int i = 0; i < 3; ++i) if (std::abs(square[i] / Interior - expected[i]) > 8.0) {
        reason = "square channel " + std::to_string(i) + " is " + std::to_string(square[i] / Interior); return false;
    }
    double window = 0, best = -1;
    uint32_t found = 0;
    for (uint32_t x = 0; x < config.width; ++x) {
        window += columns[x];
        if (x >= Side) window -= columns[x - Side];
        if (x + 1U >= Side && window > best) { best = window; found = x + 1U - Side; }
    }
    if (std::abs(static_cast<int>(found) - static_cast<int>(left)) > 4) {
        reason = "square found at " + std::to_string(found) + ", expected " + std::to_string(left); return false;
    }
    return true;
}

struct DecoderCloser { void operator()(void* decoder) const { kn_decoder_close(decoder); } };
using DecoderHandle = std::unique_ptr<void, DecoderCloser>;

DecoderHandle OpenDecoder(uint32_t width, uint32_t height, uint32_t fps, int32_t& status) {
    const KnDecoderConfig config{width, height, fps, KN_DECODER_BGRA32};
    return DecoderHandle(kn_decoder_create(&config, &status));
}

int32_t SubmitUnit(const DecoderHandle& decoder, const std::vector<uint8_t>& unit, uint64_t timestamp) {
    return kn_decoder_submit(decoder.get(), unit.data(), static_cast<uint32_t>(unit.size()), timestamp);
}

// Every freshly encoded AU goes through the real software decoder and must come
// back as its own picture before the next one is submitted.
bool DecodeChecks(const std::vector<Entry>& entries, const std::vector<Segment>& segments, uint32_t& decoded, std::string& reason) {
    constexpr uint8_t Guard = 0xCD;
    KnMediaConfig largest{};
    for (const auto& segment : segments) {
        largest.width = std::max(largest.width, segment.config.width);
        largest.height = std::max(largest.height, segment.config.height);
        largest.fps = std::max(largest.fps, segment.config.fps);
    }
    int32_t status = 0;
    DecoderHandle decoder = OpenDecoder(largest.width, largest.height, largest.fps, status);
    if (!decoder || status != KN_DECODER_OK) { reason = "create " + std::to_string(status); return false; }
    const uint32_t capacity = largest.width * largest.height * 4U;
    std::vector<uint8_t> picture(capacity + 64U);
    for (const auto& segment : segments) {
        const uint32_t stride = segment.config.width * 4U, bytes = stride * segment.config.height;
        for (uint32_t index = 0; index < segment.frames; ++index) {
            const Entry& entry = entries[segment.firstSequence - 1U + index];
            reason = "AU " + std::to_string(segment.firstSequence + index) + ": ";
            std::fill(picture.begin(), picture.end(), Guard);
            KnDecoderFrame frame{};
            status = SubmitUnit(decoder, entry.bytes, entry.timestamp);
            if (status != KN_DECODER_OK) { reason += "submit " + std::to_string(status); return false; }
            // A short buffer reports the size and keeps the picture for later.
            if (index == 0 && (kn_decoder_receive(decoder.get(), picture.data(), bytes - 1U, &frame) != KN_DECODER_BUFFER_TOO_SMALL ||
                frame.bytes != bytes || picture[0] != Guard ||
                SubmitUnit(decoder, entry.bytes, entry.timestamp) != KN_DECODER_OUTPUT_PENDING)) {
                reason += "short buffer"; return false;
            }
            status = kn_decoder_receive(decoder.get(), picture.data(), capacity, &frame);
            if (status != KN_DECODER_OK) { reason += "receive " + std::to_string(status); return false; }
            if (frame.width != segment.config.width || frame.height != segment.config.height || frame.stride != stride ||
                frame.bytes != bytes || frame.format != KN_DECODER_BGRA32 || frame.timestampMicros != entry.timestamp ||
                std::any_of(picture.begin() + bytes, picture.end(), [Guard](uint8_t value) { return value != Guard; })) {
                reason += "picture layout " + std::to_string(frame.width) + 'x' + std::to_string(frame.height); return false;
            }
            std::string detail;
            if (!PictureMatches(picture.data(), segment.config, index, detail)) { reason += detail; return false; }
            if (kn_decoder_receive(decoder.get(), picture.data(), capacity, &frame) != KN_DECODER_NEED_INPUT) {
                reason += "extra picture"; return false;
            }
            ++decoded;
        }
    }
    return true;
}

bool DecoderRejectionChecks(const std::vector<Entry>& entries, const std::vector<Segment>& segments, std::string& reason) {
    int32_t status = 0;
    const KnDecoderConfig invalid[]{ {0, 180, 30, 1}, {320, 181, 30, 1}, {3842, 2160, 30, 1}, {320, 180, 0, 1}, {320, 180, 61, 1}, {320, 180, 30, 2} };
    reason = "invalid configuration";
    for (const auto& config : invalid) {
        if (kn_decoder_create(&config, &status) || status != KN_DECODER_INVALID_ARGUMENT) return false;
    }
    if (kn_decoder_create(nullptr, &status) || status != KN_DECODER_INVALID_ARGUMENT) return false;
    kn_decoder_close(nullptr);
    const KnMediaConfig& config = segments.front().config;
    const Entry& first = entries.front();
    const Entry& second = entries[1];
    DecoderHandle decoder = OpenDecoder(config.width, config.height, config.fps, status);
    std::vector<uint8_t> picture(static_cast<size_t>(config.width) * config.height * 4U);
    const uint32_t capacity = static_cast<uint32_t>(picture.size());
    KnDecoderFrame frame{};
    reason = "invalid arguments";
    if (!decoder || second.idr || kn_decoder_submit(nullptr, first.bytes.data(), first.length, 1) != KN_DECODER_INVALID_ARGUMENT ||
        kn_decoder_submit(decoder.get(), nullptr, 16, 1) != KN_DECODER_INVALID_ARGUMENT ||
        kn_decoder_submit(decoder.get(), first.bytes.data(), 0, 1) != KN_DECODER_INVALID_ARGUMENT ||
        // Refused by its declared size, before a single byte is read.
        kn_decoder_submit(decoder.get(), first.bytes.data(), static_cast<uint32_t>(knot::kMaxAccessUnit + 1U), 1) != KN_DECODER_INVALID_ARGUMENT ||
        kn_decoder_receive(decoder.get(), picture.data(), capacity, nullptr) != KN_DECODER_INVALID_ARGUMENT) return false;
    int32_t foreign = 0;
    std::thread([&] { foreign = SubmitUnit(decoder, first.bytes, 1); }).join();
    if (foreign != KN_DECODER_INVALID_ARGUMENT) return false;
    reason = "malformed or keyframe-less input";
    const std::vector<uint8_t> garbage(64, 0xA5), bareKeyframe{0, 0, 0, 1, 0x65, 0x80};
    if (SubmitUnit(decoder, garbage, 1) != KN_DECODER_INVALID_STREAM || SubmitUnit(decoder, bareKeyframe, 1) != KN_DECODER_INVALID_STREAM ||
        SubmitUnit(decoder, second.bytes, 1) != KN_DECODER_INVALID_STREAM) return false;
    // Each refusal above left the decoder usable, and flush needs a new IDR.
    reason = "recovery after refusal and flush";
    for (int pass = 0; pass < 2; ++pass) {
        if (SubmitUnit(decoder, first.bytes, 7) != KN_DECODER_OK ||
            kn_decoder_receive(decoder.get(), picture.data(), capacity, &frame) != KN_DECODER_OK || frame.timestampMicros != 7 ||
            !PictureMatches(picture.data(), config, 0, reason) || kn_decoder_flush(decoder.get()) != KN_DECODER_OK ||
            SubmitUnit(decoder, second.bytes, 8) != KN_DECODER_INVALID_STREAM) return false;
    }
    // Damaged slice data may be concealed or refused, but never crashes, hangs
    // or yields a picture with another layout.
    reason = "damaged slice data";
    for (uint32_t seed = 1; seed <= 8; ++seed) {
        decoder = OpenDecoder(config.width, config.height, config.fps, status);
        if (!decoder) return false;
        std::vector<uint8_t> damaged = first.bytes;
        for (size_t i = damaged.size() / 2U; i < damaged.size(); i += 1U + seed) damaged[i] = static_cast<uint8_t>(damaged[i] ^ (0x11U * seed));
        const std::vector<uint8_t>* const units[]{ &damaged, &second.bytes };
        for (const auto* unit : units) {
            if (SubmitUnit(decoder, *unit, seed) != KN_DECODER_OK) continue;
            unsigned pictures = 0;
            while ((status = kn_decoder_receive(decoder.get(), picture.data(), capacity, &frame)) == KN_DECODER_OK)
                if (frame.width != config.width || frame.height != config.height || ++pictures > 4) return false;
            if (status != KN_DECODER_NEED_INPUT && status >= 0) return false;
        }
    }
    if (segments.size() < 2) return true;
    reason = "picture larger than announced";
    decoder = OpenDecoder(config.width, config.height, config.fps, status);
    const Entry& larger = entries[segments[1].firstSequence - 1U];
    return decoder && SubmitUnit(decoder, larger.bytes, 1) == KN_DECODER_OK &&
        kn_decoder_receive(decoder.get(), picture.data(), capacity, &frame) == KN_DECODER_UNSUPPORTED &&
        SubmitUnit(decoder, first.bytes, 2) == KN_DECODER_UNSUPPORTED;
}

void WriteEntries(std::ofstream& manifest, const std::vector<Entry>& entries, bool epochs) {
    manifest << ",\"accessUnits\":[";
    for (size_t i = 0; i < entries.size(); ++i) {
        const auto& entry = entries[i];
        if (i != 0) manifest << ',';
        manifest << "{\"sequence\":" << i + 1 << ",\"offset\":" << entry.offset << ",\"length\":" << entry.length
            << ",\"flags\":" << (entry.idr ? 1 : 0) << ",\"timestampMicros\":" << entry.timestamp;
        if (epochs) manifest << ",\"epoch\":" << entry.epoch;
        manifest << '}';
    }
    manifest << "]}\n";
}
}

int wmain(int argc, wchar_t** argv) {
    if (argc != 4 || (std::wstring(argv[1]) != L"--software" && std::wstring(argv[1]) != L"--hardware" &&
        std::wstring(argv[1]) != L"--software-4k" && std::wstring(argv[1]) != L"--software-4k60" &&
        std::wstring(argv[1]) != L"--software-reconfigure")) {
        std::cerr << "usage: KnotNativeMediaSynthetic.exe --software|--hardware|--software-4k|--software-4k60|--software-reconfigure fixture.h264 fixture.json\n";
        return 2;
    }
    if (!ParserChecks()) { std::cerr << "H264 parser checks failed\n"; return 1; }
    knot::Runtime runtime;
    if (FAILED(runtime.Start())) { std::cerr << "COM/MF startup failed\n"; return 1; }
    knot::Encoder encoder;
    const bool reconfigure = std::wstring(argv[1]) == L"--software-reconfigure";
    const bool fourK60 = std::wstring(argv[1]) == L"--software-4k60";
    const bool fourK = fourK60 || std::wstring(argv[1]) == L"--software-4k";
    const KnMediaConfig config = fourK ? KnMediaConfig{3840, 2160, fourK60 ? 60U : 30U, 40000000} :
        KnMediaConfig{320, 180, 30, 2000000};
    const bool software = std::wstring(argv[1]) != L"--hardware";
    std::ofstream video(argv[2], std::ios::binary | std::ios::trunc);
    if (!video) { std::cerr << "Cannot create synthetic fixture\n"; return 1; }
    const uint32_t frames = fourK60 ? 12U : (fourK ? 6U : 120U);
    std::vector<Entry> entries;
    std::vector<Segment> segments;
    const auto began = knot::Clock::now();
    HRESULT hr = S_OK;
    if (reconfigure) {
        const KnMediaConfig profiles[]{ {320, 180, 30, 2000000}, {640, 360, 60, 4000000}, {320, 180, 30, 2000000} };
        hr = EmptyDrainCheck(encoder, profiles[0]);
        for (uint32_t epoch = 0; SUCCEEDED(hr) && epoch < 3; ++epoch) {
            segments.push_back({});
            hr = EncodeSegment(encoder, profiles[epoch], true, 12, epoch, 1000000ULL + epoch * 1000000ULL,
                video, entries, segments.back());
            if (FAILED(hr)) break;
        }
    } else {
        segments.push_back({});
        hr = EncodeSegment(encoder, config, software, frames, 0, 1000000ULL, video, entries, segments.back());
    }
    video.close();
    const uint32_t expectedFrames = reconfigure ? 36U : frames;
    if (FAILED(hr) || entries.size() != expectedFrames || entries.empty() || !entries.front().idr) {
        std::cerr << "Synthetic codec incomplete: " << entries.size() << "/" << expectedFrames << " hr="
            << std::hex << static_cast<unsigned long>(hr) << std::dec << " outputMinimum=" << encoder.LastOutputMinimum()
            << " peakScratch=" << encoder.PeakOutputScratch() << '\n'; return 1;
    }
    uint32_t keyframes = 0;
    for (const auto& entry : entries) if (entry.idr) ++keyframes;
    if (keyframes < (reconfigure ? 3U : (fourK ? 1U : 2U))) { std::cerr << "Required IDR missing\n"; return 1; }
    uint32_t decoded = 0;
    std::string reason;
    if (!fourK && (!DecodeChecks(entries, segments, decoded, reason) || !DecoderRejectionChecks(entries, segments, reason))) {
        std::cerr << "Decoder checks failed after " << decoded << " pictures: " << reason << '\n'; return 1;
    }
    std::ofstream manifest(argv[3], std::ios::trunc);
    manifest << "{\"v\":1,\"synthetic\":true,\"captureInvoked\":false,\"codec\":\"h264-annexb\","
        "\"hardwareEncoder\":" << (encoder.Hardware() ? "true" : "false") << ",\"frames\":" << entries.size()
        << ",\"keyframes\":" << keyframes << ",\"parserChecks\":true";
    if (!fourK) manifest << ",\"decoderChecks\":true,\"decodedFrames\":" << decoded;
    if (reconfigure) {
        manifest << ",\"reconfigurationFixture\":true,\"drainChecks\":true,\"emptyDrainChecks\":true,\"segments\":[";
        for (size_t i = 0; i < segments.size(); ++i) {
            if (i != 0) manifest << ',';
            const auto& segment = segments[i];
            manifest << "{\"epoch\":" << segment.epoch << ",\"width\":" << segment.config.width
                << ",\"height\":" << segment.config.height << ",\"fps\":" << segment.config.fps
                << ",\"bitrate\":" << segment.config.bitrate << ",\"firstSequence\":" << segment.firstSequence
                << ",\"frames\":" << segment.frames << ",\"drainComplete\":true,\"drainInFlight\":" << segment.drainInFlight
                << ",\"firstOutputIDR\":true}";
        }
        manifest << ']';
    } else {
        const auto& segment = segments.front();
        manifest << ",\"width\":" << config.width << ",\"height\":" << config.height << ",\"fps\":" << config.fps
            << ",\"bitrate\":" << config.bitrate << ",\"drainComplete\":true,\"drainInFlight\":" << segment.drainInFlight;
        if (fourK) manifest << ",\"peakEncoderInFlight\":" << segment.peakInFlight
            << ",\"encoderCapacity\":" << knot::Encoder::Capacity << ",\"peakOutputScratchBytes\":" << segment.peakScratch
            << ",\"fixtureWallMicros\":" << std::chrono::duration_cast<std::chrono::microseconds>(knot::Clock::now() - began).count();
    }
    WriteEntries(manifest, entries, reconfigure);
    manifest.close();
    if (!manifest) return 1;
    std::cout << "PASS: " << expectedFrames << " fresh synthetic frames through actual " << (software ? "software" : "hardware")
        << " MFT; capture never linked; explicit drain complete; ";
    if (reconfigure) std::cout << "three serial profile epochs; ";
    if (fourK) std::cout << "size=" << config.width << 'x' << config.height << "; ";
    if (!fourK) std::cout << "decoded=" << decoded << "; ";
    std::cout << "IDR=" << keyframes << '\n';
    return 0;
}
