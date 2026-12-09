
#include "matix_video_plugin.h"

#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <wmcodecdsp.h>
#include <wrl/client.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <deque>
#include <cstddef>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <functional>
#include <thread>
#include <vector>
#include <condition_variable>
#include <string>
#include <mutex>
#include <memory>
#include <sstream>
#include <cstdint>
#include <utility>

#pragma comment(lib, "ws2_32.lib")
#pragma comment(lib, "mfplat.lib")
#pragma comment(lib, "mfreadwrite.lib")
#pragma comment(lib, "mfuuid.lib")
#pragma comment(lib, "wmcodecdspuuid.lib")
#pragma comment(lib, "ole32.lib")

using Microsoft::WRL::ComPtr;

namespace
{

    uint32_t ReadU32BE(const uint8_t *p)
    {
        return (static_cast<uint32_t>(p[0]) << 24) |
               (static_cast<uint32_t>(p[1]) << 16) |
               (static_cast<uint32_t>(p[2]) << 8) |
               static_cast<uint32_t>(p[3]);
    }

    uint64_t ReadU64BE(const uint8_t *p)
    {
        uint64_t value = 0;
        for (int i = 0; i < 8; ++i)
        {
            value = (value << 8) | p[i];
        }
        return value;
    }

    int64_t NowMs()
    {
        return std::chrono::duration_cast<std::chrono::milliseconds>(
                   std::chrono::steady_clock::now().time_since_epoch())
            .count();
    }

    struct PixelFrame
    {
        std::shared_ptr<const std::vector<uint8_t>> pixels;
        FlutterDesktopPixelBuffer descriptor{};
    };

    struct TextureState
    {
        std::mutex mutex;

        std::shared_ptr<const std::vector<uint8_t>> pixels;

        int width = 0;
        int height = 0;

        void Publish(
            std::vector<uint8_t> &&data,
            int frame_width,
            int frame_height)
        {
            if (data.empty())
                return;

            auto new_frame =
                std::make_shared<const std::vector<uint8_t>>(
                    std::move(data));

            {
                std::lock_guard<std::mutex> lock(mutex);

                width = frame_width;
                height = frame_height;
                pixels = std::move(new_frame);
            }
        }
        static void ReleasePixelBuffer(void *context)
        {
            delete static_cast<PixelFrame *>(context);
        }

        const FlutterDesktopPixelBuffer *CopyBuffer(
            size_t,
            size_t)
        {
            auto frame = std::make_unique<PixelFrame>();

            {
                std::lock_guard<std::mutex> lock(mutex);

                if (!pixels || pixels->empty() ||
                    width <= 0 || height <= 0)
                {
                    return nullptr;
                }

                frame->pixels = pixels;

                frame->descriptor.width =
                    static_cast<size_t>(width);

                frame->descriptor.height =
                    static_cast<size_t>(height);
            }

            frame->descriptor.buffer = frame->pixels->data();
            frame->descriptor.release_callback = ReleasePixelBuffer;
            frame->descriptor.release_context = frame.get();

            const auto *result = &frame->descriptor;

            frame.release();

            return result;
        }
    };

    std::vector<std::vector<uint8_t>> SplitNalUnits(
        const std::vector<uint8_t> &data)
    {
        std::vector<std::vector<uint8_t>> result;

        if (data.empty())
        {
            return result;
        }

        std::vector<std::pair<size_t, size_t>> starts;

        size_t i = 0;

        while (i + 3 < data.size())
        {
            if (data[i] == 0 && data[i + 1] == 0 &&
                data[i + 2] == 1)
            {
                starts.push_back({i, 3});
                i += 3;
            }
            else if (i + 4 < data.size() &&
                     data[i] == 0 && data[i + 1] == 0 &&
                     data[i + 2] == 0 && data[i + 3] == 1)
            {
                starts.push_back({i, 4});
                i += 4;
            }
            else
            {
                ++i;
            }
        }

        if (!starts.empty())
        {
            for (size_t n = 0; n < starts.size(); ++n)
            {
                size_t begin = starts[n].first + starts[n].second;
                size_t end = n + 1 < starts.size()
                                 ? starts[n + 1].first
                                 : data.size();

                while (end > begin && data[end - 1] == 0)
                {
                    --end;
                }

                if (end > begin)
                {
                    result.emplace_back(data.begin() + begin, data.begin() + end);
                }
            }

            return result;
        }

        size_t offset = 0;

        while (offset + 4 <= data.size())
        {
            uint32_t length = ReadU32BE(data.data() + offset);
            offset += 4;

            if (length == 0 || length > data.size() - offset)
            {
                result.clear();
                break;
            }

            result.emplace_back(
                data.begin() + offset,
                data.begin() + offset + length);

            offset += length;
        }

        if (!result.empty() && offset == data.size())
        {
            return result;
        }

        result.clear();
        result.push_back(data);
        return result;
    }

    void AppendStartCode(
        std::vector<uint8_t> &output,
        const std::vector<uint8_t> &nal)
    {
        output.push_back(0);
        output.push_back(0);
        output.push_back(0);
        output.push_back(1);
        output.insert(output.end(), nal.begin(), nal.end());
    }
    std::wstring GetActivateString(IMFActivate *activate, REFGUID key)
    {
        WCHAR *text = nullptr;
        UINT32 length = 0;
        std::wstring result;

        if (SUCCEEDED(activate->GetAllocatedString(key, &text, &length)) && text)
        {
            result.assign(text, length);
        }

        if (text)
            CoTaskMemFree(text);

        return result;
    }

    void LogH264DecoderCandidates()
    {
        MFT_REGISTER_TYPE_INFO input_info{};
        input_info.guidMajorType = MFMediaType_Video;
        input_info.guidSubtype = MFVideoFormat_H264;

        IMFActivate **activates = nullptr;
        UINT32 count = 0;

        HRESULT hr = MFTEnumEx(
            MFT_CATEGORY_VIDEO_DECODER,
            MFT_ENUM_FLAG_SYNCMFT |
                MFT_ENUM_FLAG_ASYNCMFT |
                MFT_ENUM_FLAG_HARDWARE |
                MFT_ENUM_FLAG_LOCALMFT |
                MFT_ENUM_FLAG_SORTANDFILTER,
            &input_info,
            nullptr,
            &activates,
            &count);

        if (FAILED(hr))
        {
            OutputDebugStringA("MATIX VIDEO: MFT diagnostic enumeration failed\n");
            return;
        }

        OutputDebugStringA(
            ("MATIX VIDEO: H264 decoder MFT candidates = " +
             std::to_string(count) + "\n")
                .c_str());

        for (UINT32 i = 0; i < count; ++i)
        {
            UINT32 transform_flags = 0;
            activates[i]->GetUINT32(MF_TRANSFORM_FLAGS_Attribute, &transform_flags);

            const std::wstring name =
                GetActivateString(activates[i], MFT_FRIENDLY_NAME_Attribute);

            const std::wstring hardware_url =
                GetActivateString(activates[i], MFT_ENUM_HARDWARE_URL_Attribute);

            std::wostringstream line;
            line << L"MATIX VIDEO: MFT[" << i << L"] name=" << name
                 << L" transformFlags=0x" << std::hex << transform_flags
                 << std::dec << L" hardwareUrl="
                 << (hardware_url.empty() ? L"(none)" : hardware_url.c_str())
                 << L"\n";

            OutputDebugStringW(line.str().c_str());

            activates[i]->Release();
        }

        if (activates)
            CoTaskMemFree(activates);
    }
    inline uint8_t ClampToByte(int value)
    {
        if (value < 0)
            return 0;

        if (value > 255)
            return 255;

        return static_cast<uint8_t>(value);
    }

    // Converts NV12 to BGRA (B,G,R,A byte order in memory).
    // Same coefficients as the previous implementation, but each
    // chroma pair is evaluated once and shared by two pixels.
    // Converts rows [y_begin, y_end) of an NV12 frame to RGBA byte order
    // (R,G,B,A in memory), which is what Flutter's Windows pixel buffer expects.
    void ConvertNv12ToBgraRows(
        const uint8_t *y_plane,
        size_t y_pitch,
        const uint8_t *uv_plane,
        size_t uv_pitch,
        int width,
        int y_begin,
        int y_end,
        bool full_range,
        bool bt601,
        uint8_t *destination)
    {
        const int luma_scale = full_range ? 256 : 298;
        const int luma_offset = full_range ? 0 : 16;

        int coeff_rv = 0;
        int coeff_gu = 0;
        int coeff_gv = 0;
        int coeff_bu = 0;

        if (full_range)
        {
            if (bt601)
            {
                coeff_rv = 359;
                coeff_gu = -88;
                coeff_gv = -183;
                coeff_bu = 454;
            }
            else
            {
                coeff_rv = 403;
                coeff_gu = -48;
                coeff_gv = -120;
                coeff_bu = 475;
            }
        }
        else
        {
            if (bt601)
            {
                coeff_rv = 409;
                coeff_gu = -100;
                coeff_gv = -208;
                coeff_bu = 516;
            }
            else
            {
                coeff_rv = 459;
                coeff_gu = -55;
                coeff_gv = -136;
                coeff_bu = 541;
            }
        }

        for (int y = y_begin; y < y_end; ++y)
        {
            const uint8_t *y_row =
                y_plane + static_cast<size_t>(y) * y_pitch;

            const uint8_t *uv_row =
                uv_plane + static_cast<size_t>(y >> 1) * uv_pitch;

            uint32_t *out_row = reinterpret_cast<uint32_t *>(
                destination +
                static_cast<size_t>(y) * static_cast<size_t>(width) * 4);

            for (int x = 0; x < width; x += 2)
            {
                const int u = static_cast<int>(uv_row[x]) - 128;
                const int v = static_cast<int>(uv_row[x + 1]) - 128;

                const int r_add = coeff_rv * v + 128;
                const int g_add = coeff_gu * u + coeff_gv * v + 128;
                const int b_add = coeff_bu * u + 128;

                const int pixel_count = (x + 1 < width) ? 2 : 1;

                for (int k = 0; k < pixel_count; ++k)
                {
                    int luma =
                        static_cast<int>(y_row[x + k]) - luma_offset;

                    if (luma < 0)
                        luma = 0;

                    const int scaled = luma_scale * luma;

                    const uint32_t r = ClampToByte((scaled + r_add) >> 8);
                    const uint32_t g = ClampToByte((scaled + g_add) >> 8);
                    const uint32_t b = ClampToByte((scaled + b_add) >> 8);

                    out_row[x + k] =
                        0xFF000000u | (b << 16) | (g << 8) | r;
                }
            }
        }
    }

    // Splits the frame into horizontal bands and converts them in parallel.
    void ConvertNv12ToBgra(
        const uint8_t *y_plane,
        size_t y_pitch,
        const uint8_t *uv_plane,
        size_t uv_pitch,
        int width,
        int height,
        bool full_range,
        bool bt601,
        uint8_t *destination)
    {
        const unsigned int cores = std::thread::hardware_concurrency();

        int worker_count =
            static_cast<int>(std::min(4u, cores == 0 ? 1u : cores));

        if (height < 128)
            worker_count = 1;

        if (worker_count <= 1)
        {
            ConvertNv12ToBgraRows(
                y_plane, y_pitch, uv_plane, uv_pitch,
                width, 0, height, full_range, bt601, destination);
            return;
        }

        // Even band height keeps each band aligned to chroma row pairs.
        const int rows_per_band =
            (((height + worker_count - 1) / worker_count) + 1) & ~1;

        const int first_end = std::min(rows_per_band, height);

        std::vector<std::thread> threads;
        threads.reserve(static_cast<size_t>(worker_count));

        int begin = first_end;

        while (begin < height)
        {
            const int end = std::min(begin + rows_per_band, height);

            threads.emplace_back(
                ConvertNv12ToBgraRows,
                y_plane, y_pitch, uv_plane, uv_pitch,
                width, begin, end, full_range, bt601, destination);

            begin = end;
        }

        // The calling thread converts the first band itself.
        ConvertNv12ToBgraRows(
            y_plane, y_pitch, uv_plane, uv_pitch,
            width, 0, first_end, full_range, bt601, destination);

        for (auto &worker : threads)
            worker.join();
    }
    struct Nv12Job
    {
        ComPtr<IMFSample> sample;
        int width = 0;
        int height = 0;
        int coded_height = 0;
        int stride_hint = 0;
        bool full_range = false;
        bool bt601 = false;
    };

    struct ConverterState
    {
        std::mutex mutex;
        std::condition_variable cv;
        std::shared_ptr<Nv12Job> pending;
        bool quit = false;
    };

    bool ConvertNv12Job(
        const Nv12Job &job,
        std::vector<uint8_t> &output,
        std::string &error)
    {
        if (!job.sample)
        {
            error = "Converter job has no sample";
            return false;
        }

        ComPtr<IMFMediaBuffer> buffer;

        HRESULT hr = job.sample->GetBufferByIndex(0, &buffer);

        if (FAILED(hr) || !buffer)
        {
            error = "Converter could not get output buffer";
            return false;
        }

        BYTE *source = nullptr;
        LONG pitch = 0;
        DWORD current_length = 0;
        bool locked_2d = false;
        bool locked_linear = false;

        ComPtr<IMF2DBuffer> buffer_2d;

        if (SUCCEEDED(buffer.As(&buffer_2d)) && buffer_2d)
        {
            if (FAILED(buffer_2d->GetContiguousLength(&current_length)))
            {
                current_length = 0;
                buffer->GetCurrentLength(&current_length);
            }

            if (SUCCEEDED(buffer_2d->Lock2D(&source, &pitch)))
                locked_2d = true;
        }

        if (!locked_2d)
        {
            DWORD maximum_length = 0;
            source = nullptr;

            hr = buffer->Lock(&source, &maximum_length, &current_length);

            if (FAILED(hr))
            {
                error = "Converter could not lock output buffer";
                return false;
            }

            locked_linear = true;
            pitch = job.stride_hint;
        }

        auto unlock_job_buffer = [&]()
        {
            if (locked_2d)
            {
                buffer_2d->Unlock2D();
                locked_2d = false;
            }

            if (locked_linear)
            {
                buffer->Unlock();
                locked_linear = false;
            }
        };

        if (!source || pitch <= 0)
        {
            unlock_job_buffer();
            error = "Converter got a null buffer or non-positive pitch";
            return false;
        }

        const size_t stride = static_cast<size_t>(pitch);

        if (stride < static_cast<size_t>(job.width))
        {
            unlock_job_buffer();
            error = "Converter pitch is smaller than the frame width";
            return false;
        }

        const size_t plane_rows = static_cast<size_t>(
            job.coded_height > 0 ? job.coded_height : job.height);

        const size_t required_size = stride * plane_rows * 3 / 2;

        if (current_length < required_size)
        {
            unlock_job_buffer();
            error = "Converter output buffer is too small";
            return false;
        }

        output.resize(
            static_cast<size_t>(job.width) *
            static_cast<size_t>(job.height) * 4);

        const uint8_t *y_plane = source;
        const uint8_t *uv_plane = source + stride * plane_rows;

        ConvertNv12ToBgra(
            y_plane,
            stride,
            uv_plane,
            stride,
            job.width,
            job.height,
            job.full_range,
            job.bt601,
            output.data());

        unlock_job_buffer();
        return true;
    }
        class AudioRenderer
    {
    public:
        static AudioRenderer &Instance()
        {
            // Intentionally never destroyed: the render thread is detached.
            static AudioRenderer *instance = new AudioRenderer();
            return *instance;
        }

        // Expects 48 kHz, 16-bit, stereo PCM (4 bytes per frame).
        void Push(const uint8_t *data, size_t size)
        {
            if (!data || size == 0 || failed_.load())
                return;

            std::call_once(start_flag_, [this]()
                           { std::thread(&AudioRenderer::Run, this).detach(); });

            std::lock_guard<std::mutex> lock(mutex_);

            ring_.insert(ring_.end(), data, data + size);

            if (ring_.size() > kMaxBufferedBytes)
            {
                size_t drop = ring_.size() - kMaxBufferedBytes;
                drop -= drop % 4;

                if (drop > 0)
                {
                    ring_.erase(
                        ring_.begin(),
                        ring_.begin() + static_cast<std::ptrdiff_t>(drop));

                    ++overruns_;
                }
            }
        }

        void Clear()
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ring_.clear();
        }

        bool Ready() const { return ready_.load(); }
        int64_t PlayedBytes() const { return played_bytes_.load(); }
        int64_t Overruns() const { return overruns_.load(); }

    private:
        static constexpr size_t kMaxBufferedBytes = 19200; // 100 ms

        void Run()
        {
            const HRESULT com_result =
                CoInitializeEx(nullptr, COINIT_MULTITHREADED);

            RunInner();

            if (SUCCEEDED(com_result))
                CoUninitialize();
        }

        void RunInner()
        {
            ComPtr<IMMDeviceEnumerator> enumerator;

            HRESULT hr = CoCreateInstance(
                __uuidof(MMDeviceEnumerator),
                nullptr,
                CLSCTX_ALL,
                IID_PPV_ARGS(&enumerator));

            if (FAILED(hr))
            {
                Fail("could not create device enumerator", hr);
                return;
            }

            ComPtr<IMMDevice> device;

            hr = enumerator->GetDefaultAudioEndpoint(
                eRender, eConsole, &device);

            if (FAILED(hr) || !device)
            {
                Fail("no default audio output device", hr);
                return;
            }

            ComPtr<IAudioClient> client;

            hr = device->Activate(
                __uuidof(IAudioClient),
                CLSCTX_ALL,
                nullptr,
                reinterpret_cast<void **>(client.GetAddressOf()));

            if (FAILED(hr) || !client)
            {
                Fail("could not activate audio client", hr);
                return;
            }

            WAVEFORMATEX format{};
            format.wFormatTag = WAVE_FORMAT_PCM;
            format.nChannels = 2;
            format.nSamplesPerSec = 48000;
            format.wBitsPerSample = 16;
            format.nBlockAlign = 4;
            format.nAvgBytesPerSec = 48000 * 4;
            format.cbSize = 0;

            hr = client->Initialize(
                AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM |
                    AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
                1000000, // 100 ms buffer, in 100 ns units
                0,
                &format,
                nullptr);

            if (FAILED(hr))
            {
                Fail("audio client Initialize failed", hr);
                return;
            }

            UINT32 buffer_frames = 0;

            hr = client->GetBufferSize(&buffer_frames);

            if (FAILED(hr) || buffer_frames == 0)
            {
                Fail("GetBufferSize failed", hr);
                return;
            }

            ComPtr<IAudioRenderClient> render;

            hr = client->GetService(IID_PPV_ARGS(&render));

            if (FAILED(hr) || !render)
            {
                Fail("could not get render client", hr);
                return;
            }

            hr = client->Start();

            if (FAILED(hr))
            {
                Fail("audio client Start failed", hr);
                return;
            }

            ready_ = true;
            OutputDebugStringA("MATIX AUDIO: WASAPI output started\n");

            for (;;)
            {
                UINT32 padding = 0;

                if (FAILED(client->GetCurrentPadding(&padding)))
                {
                    Fail("GetCurrentPadding failed", E_FAIL);
                    return;
                }

                const UINT32 frames_free =
                    buffer_frames > padding ? buffer_frames - padding : 0;

                {
                    std::lock_guard<std::mutex> lock(mutex_);

                    const size_t available_frames = ring_.size() / 4;

                    const UINT32 frames_to_write = static_cast<UINT32>(
                        std::min<size_t>(available_frames, frames_free));

                    if (frames_to_write > 0)
                    {
                        BYTE *destination = nullptr;

                        if (SUCCEEDED(render->GetBuffer(
                                frames_to_write, &destination)) &&
                            destination)
                        {
                            const size_t bytes =
                                static_cast<size_t>(frames_to_write) * 4;

                            for (size_t i = 0; i < bytes; ++i)
                                destination[i] = ring_[i];

                            ring_.erase(
                                ring_.begin(),
                                ring_.begin() +
                                    static_cast<std::ptrdiff_t>(bytes));

                            render->ReleaseBuffer(frames_to_write, 0);

                            played_bytes_ += static_cast<int64_t>(bytes);
                        }
                    }
                }

                std::this_thread::sleep_for(std::chrono::milliseconds(5));
            }
        }

        void Fail(const char *reason, HRESULT hr)
        {
            failed_ = true;
            ready_ = false;

            OutputDebugStringA(
                (std::string("MATIX AUDIO: output failed: ") + reason +
                 " hr=" +
                 std::to_string(static_cast<unsigned long>(hr)) + "\n")
                    .c_str());
        }

        std::mutex mutex_;
        std::deque<uint8_t> ring_;
        std::once_flag start_flag_;

        std::atomic<bool> ready_{false};
        std::atomic<bool> failed_{false};
        std::atomic<int64_t> played_bytes_{0};
        std::atomic<int64_t> overruns_{0};
    };

    // Which session is audible. Until setAudioSource is called once, the
    // first session that produces audio is audible.
    std::mutex g_audio_mutex;
    std::string g_audio_source;
    bool g_audio_source_set = false;
    std::string g_audio_auto_source;

    bool IsAudioActive(const std::string &session)
    {
        std::lock_guard<std::mutex> lock(g_audio_mutex);

        if (g_audio_source_set)
            return g_audio_source == session;

        if (g_audio_auto_source.empty())
            g_audio_auto_source = session;

        return g_audio_auto_source == session;
    }

    bool IsAudioSelected(const std::string &session)
    {
        std::lock_guard<std::mutex> lock(g_audio_mutex);

        return g_audio_source_set ? g_audio_source == session
                                  : g_audio_auto_source == session;
    }

    void SetAudioSource(const std::string &session)
    {
        {
            std::lock_guard<std::mutex> lock(g_audio_mutex);
            g_audio_source_set = true;
            g_audio_source = session;
        }

        AudioRenderer::Instance().Clear();
    }

    void ReleaseAudioSession(const std::string &session)
    {
        bool was_active = false;

        {
            std::lock_guard<std::mutex> lock(g_audio_mutex);

            if (g_audio_auto_source == session)
            {
                g_audio_auto_source.clear();
                was_active = true;
            }

            if (g_audio_source_set && g_audio_source == session)
                was_active = true;
        }

        if (was_active)
            AudioRenderer::Instance().Clear();
    }
    class H264Decoder
    {
    public:
        const std::string &GetLastError() const
        {
            return last_error_;
        }
        void SetLastError()
        {
            last_error_.clear();
        }

        void SetLastError(const std::string &error)
        {
            last_error_ = error;
        }
        const std::string &GetDecoderName() const
        {
            return decoder_name_;
        }

        bool IsHardwareDecoder() const
        {
            return decoder_is_hardware_;
        }

        uint64_t LastConvertUs() const
        {
            return last_convert_us_;
        }
        void SetSkipOutputConversion(bool skip)
        {
            skip_output_conversion_ = skip;
        }
        void SetFrameSink(std::function<void(std::shared_ptr<Nv12Job>)> sink)
        {
            frame_sink_ = std::move(sink);
        }
        H264Decoder() = default;

        ~H264Decoder()
        {
            Reset();
        }

        void Reset()
        {
            output_subtype_ = GUID_NULL;
            last_sample_time_ = -1;
            if (transform_)
            {
                transform_->ProcessMessage(
                    MFT_MESSAGE_COMMAND_FLUSH, 0);

                transform_->ProcessMessage(
                    MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);

                transform_->ProcessMessage(
                    MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
            }

            transform_.Reset();
            input_type_.Reset();
            output_type_.Reset();

            width_ = 0;
            height_ = 0;
            output_stride_ = 0;

            sps_.clear();
            pps_.clear();

            ready_ = false;
            keyframe_seen_ = false;
        }

        bool Configure(int width, int height)
        {

            if (width <= 0 || height <= 0)
                return false;

            if (ready_ && width_ == width && height_ == height)
                return true;

            auto saved_sps = sps_;
            auto saved_pps = pps_;

            Reset();

            sps_ = std::move(saved_sps);
            pps_ = std::move(saved_pps);

            width_ = width;
            height_ = height;

            MFT_REGISTER_TYPE_INFO input_info{};
            input_info.guidMajorType = MFMediaType_Video;
            input_info.guidSubtype = MFVideoFormat_H264;

            static std::once_flag candidates_logged;
            std::call_once(candidates_logged, []()
                           { LogH264DecoderCandidates(); });

            IMFActivate **activates = nullptr;
            UINT32 count = 0;

            HRESULT hr = MFTEnumEx(
                MFT_CATEGORY_VIDEO_DECODER,
                MFT_ENUM_FLAG_SYNCMFT |
                    MFT_ENUM_FLAG_LOCALMFT |
                    MFT_ENUM_FLAG_SORTANDFILTER,
                &input_info,
                nullptr,
                &activates,
                &count);

            if (FAILED(hr) || count == 0)
            {
                if (activates)
                    CoTaskMemFree(activates);

                last_error_ = "No Media Foundation H264 decoder found";
                return false;
            }

            decoder_name_ = "Unknown";
            decoder_is_hardware_ = false;

            {
                const std::wstring wide_name =
                    GetActivateString(activates[0], MFT_FRIENDLY_NAME_Attribute);

                if (!wide_name.empty())
                {
                    std::string narrow;
                    narrow.reserve(wide_name.size());

                    for (wchar_t ch : wide_name)
                    {
                        narrow.push_back(
                            (ch >= 32 && ch < 127) ? static_cast<char>(ch) : '?');
                    }

                    decoder_name_ = narrow;
                }

                decoder_is_hardware_ =
                    !GetActivateString(
                         activates[0], MFT_ENUM_HARDWARE_URL_Attribute)
                         .empty();
            }

            hr = activates[0]->ActivateObject(
                IID_PPV_ARGS(&transform_));

            for (UINT32 i = 0; i < count; ++i)
                activates[i]->Release();

            CoTaskMemFree(activates);

            if (FAILED(hr) || !transform_)
            {
                last_error_ = "Could not activate H264 decoder";
                return false;
            }

            {
                ComPtr<IMFAttributes> mft_attributes;
                UINT32 d3d11_aware = 0;

                if (SUCCEEDED(transform_->GetAttributes(&mft_attributes)) &&
                    mft_attributes)
                {
                    mft_attributes->GetUINT32(MF_SA_D3D11_AWARE, &d3d11_aware);
                }

                OutputDebugStringA(
                    ("MATIX VIDEO: Selected decoder=" + decoder_name_ +
                     " hardwareUrl=" +
                     (decoder_is_hardware_ ? "yes" : "no") +
                     " d3d11Aware=" + std::to_string(d3d11_aware) + "\n")
                        .c_str());
            }
            {
                // Ask the decoder to output frames as soon as they are decoded
                // instead of holding them for reordering.
                ComPtr<IMFAttributes> latency_attributes;

                HRESULT latency_hr =
                    transform_->GetAttributes(&latency_attributes);

                if (SUCCEEDED(latency_hr) && latency_attributes)
                {
                    latency_hr =
                        latency_attributes->SetUINT32(MF_LOW_LATENCY, TRUE);
                }
                {
                    // Set MATIX_LOW_LATENCY=0 before launching to disable it.
                    char ll_env_value[8] = {};

                    const DWORD ll_env_length = GetEnvironmentVariableA(
                        "MATIX_LOW_LATENCY",
                        ll_env_value,
                        static_cast<DWORD>(sizeof(ll_env_value)));

                    const bool ll_enabled =
                        !(ll_env_length == 1 && ll_env_value[0] == '0');

                    ComPtr<IMFAttributes> ll_attributes;

                    HRESULT ll_result =
                        transform_->GetAttributes(&ll_attributes);

                    if (SUCCEEDED(ll_result) && ll_attributes)
                    {
                        ll_result = ll_attributes->SetUINT32(
                            MF_LOW_LATENCY,
                            ll_enabled ? TRUE : FALSE);
                    }

                    OutputDebugStringA(
                        SUCCEEDED(ll_result)
                            ? (ll_enabled
                                   ? "MATIX VIDEO: Low-latency mode ON\n"
                                   : "MATIX VIDEO: Low-latency mode OFF (MATIX_LOW_LATENCY=0)\n")
                            : "MATIX VIDEO: Low-latency mode could not be set\n");
                }
            }
            if (FAILED(hr) || !transform_)
            {
                last_error_ = "Could not activate H264 decoder";
                return false;
            }

            hr = MFCreateMediaType(&input_type_);
            if (FAILED(hr))
            {
                last_error_ = "Could not create H264 input media type";
                return false;
            }

            // Configure frame rate and pixel aspect ratio.
            hr = input_type_->SetUINT64(
                MF_MT_FRAME_RATE,
                (static_cast<UINT64>(60) << 32) | 1);

            if (FAILED(hr))
            {
                last_error_ = "Could not set input frame rate";
                return false;
            }

            hr = input_type_->SetUINT64(
                MF_MT_PIXEL_ASPECT_RATIO,
                (static_cast<UINT64>(1) << 32) | 1);

            if (FAILED(hr))
            {
                last_error_ = "Could not set pixel aspect ratio";
                return false;
            }

            hr = input_type_->SetGUID(
                MF_MT_MAJOR_TYPE, MFMediaType_Video);

            if (FAILED(hr))
            {
                last_error_ = "Could not set input major type";
                return false;
            }

            input_type_->SetGUID(
                MF_MT_SUBTYPE, MFVideoFormat_H264);

            input_type_->SetUINT64(
                MF_MT_FRAME_SIZE,
                (static_cast<UINT64>(width_) << 32) |
                    static_cast<UINT32>(height_));

            input_type_->SetUINT32(
                MF_MT_INTERLACE_MODE,
                MFVideoInterlace_Progressive);

            hr = transform_->SetInputType(
                0, input_type_.Get(), 0);

            if (FAILED(hr))
            {
                last_error_ = "H264 decoder rejected input type";
                return false;
            }

            if (!ConfigureOutputType())
                return false;

            transform_->ProcessMessage(
                MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);

            transform_->ProcessMessage(
                MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);

            ready_ = true;
            keyframe_seen_ = false;

            OutputDebugStringA(
                "MATIX VIDEO: H264 decoder initialized\n");

            return true;
        }

        void SetConfiguration(
            const std::vector<uint8_t> &packet)
        {
            auto nals = SplitNalUnits(packet);

            for (const auto &nal : nals)
            {
                if (nal.empty())
                    continue;

                int type = nal[0] & 0x1F;

                if (type == 7)
                    sps_ = nal;

                if (type == 8)
                    pps_ = nal;
            }
        }

        bool Decode(
            const std::vector<uint8_t> &packet,
            bool keyframe,
            uint64_t pts,
            std::vector<uint8_t> &bgra)
        {
            if (!ready_ || packet.empty())
                return false;

            if (keyframe)
                keyframe_seen_ = true;

            if (!keyframe_seen_)
                return false;

            auto nals = SplitNalUnits(packet);

            if (nals.empty())
                return false;

            std::vector<uint8_t> annex_b;

            if (!sps_.empty())
                AppendStartCode(annex_b, sps_);

            if (!pps_.empty())
                AppendStartCode(annex_b, pps_);

            for (const auto &nal : nals)
            {
                if (nal.empty())
                    continue;

                int type = nal[0] & 0x1F;

                if (type == 7 || type == 8 || type == 9)
                    continue;

                AppendStartCode(annex_b, nal);
            }

            if (annex_b.empty())
                return false;

            ComPtr<IMFSample> input_sample;
            ComPtr<IMFMediaBuffer> input_buffer;

            HRESULT hr = MFCreateSample(&input_sample);

            if (FAILED(hr))
                return false;

            hr = MFCreateMemoryBuffer(
                static_cast<DWORD>(annex_b.size()),
                &input_buffer);

            if (FAILED(hr))
                return false;

            BYTE *destination = nullptr;
            DWORD maximum_length = 0;
            DWORD current_length = 0;

            hr = input_buffer->Lock(
                &destination,
                &maximum_length,
                &current_length);

            if (FAILED(hr))
                return false;

            memcpy(destination, annex_b.data(), annex_b.size());

            input_buffer->Unlock();

            hr = input_buffer->SetCurrentLength(
                static_cast<DWORD>(annex_b.size()));

            if (FAILED(hr))
                return false;

            hr = input_sample->AddBuffer(input_buffer.Get());

            if (FAILED(hr))
                return false;

            input_sample->SetSampleTime(
                static_cast<LONGLONG>(pts * 10ULL));

            input_sample->SetSampleDuration(333333);

            hr = transform_->ProcessInput(
                0,
                input_sample.Get(),
                0);

            if (hr == MF_E_NOTACCEPTING)
            {
                // Drain pending output before retrying input.
                std::vector<uint8_t> pending;

                for (int i = 0; i < 8; ++i)
                {
                    pending.clear();

                    if (!ReadOutput(pending))
                        break;
                }

                hr = transform_->ProcessInput(
                    0,
                    input_sample.Get(),
                    0);
            }

            if (FAILED(hr))
            {
                last_error_ =
                    "Media Foundation ProcessInput failed: " +
                    std::to_string(
                        static_cast<unsigned long>(hr));

                return false;
            }

            return ReadOutput(bgra);
        }

    private:
        // The decoder buffer is usually taller than the visible image
        // (for example 2400 rows for a 2392-row picture). The chroma plane
        // starts after the full buffer height, not after the visible height.
        void RefreshOutputLayout()
        {
            coded_height_ = height_;

            ComPtr<IMFMediaType> current;

            if (!transform_ ||
                FAILED(transform_->GetOutputCurrentType(0, &current)) ||
                !current)
            {
                return;
            }

            UINT32 frame_w = 0;
            UINT32 frame_h = 0;

            if (SUCCEEDED(MFGetAttributeSize(
                    current.Get(), MF_MT_FRAME_SIZE, &frame_w, &frame_h)) &&
                frame_h >= static_cast<UINT32>(height_))
            {
                coded_height_ = static_cast<int>(frame_h);
            }
        }
        void LogOutputTypeDetails()
        {
            if (!transform_)
                return;

            ComPtr<IMFMediaType> current;

            if (FAILED(transform_->GetOutputCurrentType(0, &current)) || !current)
            {
                OutputDebugStringA("MATIX VIDEO: Could not read current output type\n");
                return;
            }

            UINT32 frame_w = 0;
            UINT32 frame_h = 0;
            MFGetAttributeSize(current.Get(), MF_MT_FRAME_SIZE, &frame_w, &frame_h);

            MFVideoArea area{};
            const bool has_aperture = SUCCEEDED(current->GetBlob(
                MF_MT_MINIMUM_DISPLAY_APERTURE,
                reinterpret_cast<UINT8 *>(&area),
                sizeof(area),
                nullptr));

            UINT32 stride_raw = 0;
            UINT32 matrix = 0;
            UINT32 range = 0;

            const bool has_stride = SUCCEEDED(
                current->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride_raw));
            const bool has_matrix = SUCCEEDED(
                current->GetUINT32(MF_MT_YUV_MATRIX, &matrix));
            const bool has_range = SUCCEEDED(
                current->GetUINT32(MF_MT_VIDEO_NOMINAL_RANGE, &range));

            MFT_OUTPUT_STREAM_INFO stream_info{};
            transform_->GetOutputStreamInfo(0, &stream_info);

            std::ostringstream log;
            log << "MATIX VIDEO: Output type frame=" << frame_w << "x" << frame_h
                << " session=" << width_ << "x" << height_;

            if (has_aperture)
            {
                log << " aperture=" << area.Area.cx << "x" << area.Area.cy
                    << " offset=" << area.OffsetX.value << ","
                    << area.OffsetY.value;
            }
            else
            {
                log << " aperture=none";
            }

            log << " stride="
                << (has_stride ? std::to_string(static_cast<LONG>(stride_raw))
                               : std::string("none"))
                << " storedStride=" << output_stride_
                << " matrix="
                << (has_matrix ? std::to_string(matrix) : std::string("none"))
                << " range="
                << (has_range ? std::to_string(range) : std::string("none"))
                << " cbSize=" << stream_info.cbSize
                << " cbAlignment=" << stream_info.cbAlignment
                << " streamFlags=0x" << std::hex << stream_info.dwFlags
                << std::dec << "\n";

            OutputDebugStringA(log.str().c_str());
        }
        bool ConfigureOutputType()
        {
            output_type_.Reset();
            output_stride_ = 0;
            output_subtype_ = GUID_NULL;
            coded_height_ = 0;
            layout_checked_ = false;
            // Prefer RGB32: Media Foundation handles YUV-to-RGB conversion.
            // Keep NV12 as a fallback for decoders that do not offer RGB32.
            const GUID preferred_formats[] = {
                MFVideoFormat_NV12};

            for (const GUID &preferred : preferred_formats)
            {
                for (DWORD index = 0; index < 32; ++index)
                {
                    IMFMediaType *candidate = nullptr;

                    HRESULT hr = transform_->GetOutputAvailableType(
                        0, index, &candidate);

                    if (hr == MF_E_NO_MORE_TYPES)
                        break;

                    if (FAILED(hr) || !candidate)
                        continue;

                    GUID subtype = GUID_NULL;

                    hr = candidate->GetGUID(
                        MF_MT_SUBTYPE, &subtype);

                    if (SUCCEEDED(hr) &&
                        IsEqualGUID(subtype, preferred))
                    {
                        hr = transform_->SetOutputType(
                            0, candidate, 0);

                        if (SUCCEEDED(hr))
                        {
                            output_type_.Attach(candidate);
                            output_subtype_ = preferred;

                            UINT32 raw_stride = 0;

                            if (SUCCEEDED(output_type_->GetUINT32(
                                    MF_MT_DEFAULT_STRIDE,
                                    &raw_stride)))
                            {
                                LONG signed_stride =
                                    static_cast<LONG>(raw_stride);

                                output_stride_ =
                                    signed_stride < 0
                                        ? -signed_stride
                                        : signed_stride;
                            }
                            else
                            {
                                output_stride_ =
                                    IsEqualGUID(
                                        preferred,
                                        MFVideoFormat_RGB32)
                                        ? width_ * 4
                                        : width_;
                            }

                            if (output_stride_ <= 0)
                            {
                                output_stride_ =
                                    IsEqualGUID(
                                        preferred,
                                        MFVideoFormat_RGB32)
                                        ? width_ * 4
                                        : width_;
                            }

                            OutputDebugStringA(
                                IsEqualGUID(
                                    preferred,
                                    MFVideoFormat_RGB32)
                                    ? "MATIX VIDEO: RGB32 output selected\n"
                                    : "MATIX VIDEO: NV12 fallback selected\n");

                            LogOutputTypeDetails();

                            return true;
                        }
                    }

                    candidate->Release();
                }
            }

            last_error_ =
                "Decoder does not support RGB32 or NV12 output";

            OutputDebugStringA(
                (last_error_ + "\n").c_str());

            return false;
        }

        bool ReadOutput(std::vector<uint8_t> &bgra)
        {
            for (int attempt = 0; attempt < 4; ++attempt)
            {
                MFT_OUTPUT_STREAM_INFO stream_info{};

                HRESULT hr = transform_->GetOutputStreamInfo(
                    0, &stream_info);

                if (FAILED(hr))
                {
                    last_error_ = "GetOutputStreamInfo failed";
                    return false;
                }

                const bool is_rgb32 =
                    IsEqualGUID(output_subtype_, MFVideoFormat_RGB32);

                const size_t minimum_pitch =
                    static_cast<size_t>(width_) * (is_rgb32 ? 4 : 1);

                const size_t requested_stride =
                    std::max(
                        static_cast<size_t>(output_stride_),
                        minimum_pitch);

                const size_t requested_size =
                    is_rgb32
                        ? requested_stride * static_cast<size_t>(height_)
                        : requested_stride * static_cast<size_t>(height_) * 3 / 2;

                if (requested_size == 0 || requested_size > MAXDWORD)
                {
                    last_error_ = "Invalid decoder output buffer size";
                    return false;
                }

                const bool decoder_provides_samples =
                    (stream_info.dwFlags &
                     MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0;

                ComPtr<IMFSample> output_sample;
                ComPtr<IMFMediaBuffer> output_buffer;

                MFT_OUTPUT_DATA_BUFFER output_data{};
                output_data.dwStreamID = 0;

                if (!decoder_provides_samples)
                {
                    DWORD buffer_size = stream_info.cbSize;

                    if (buffer_size < requested_size)
                        buffer_size = static_cast<DWORD>(requested_size);

                    hr = MFCreateSample(&output_sample);

                    if (FAILED(hr))
                        return false;

                    hr = MFCreateMemoryBuffer(
                        buffer_size,
                        &output_buffer);

                    if (FAILED(hr))
                        return false;

                    hr = output_sample->AddBuffer(output_buffer.Get());

                    if (FAILED(hr))
                        return false;

                    output_data.pSample = output_sample.Get();
                }

                DWORD status = 0;

                hr = transform_->ProcessOutput(
                    0, 1, &output_data, &status);

                if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT)
                {
                    if (output_data.pEvents)
                        output_data.pEvents->Release();

                    return false;
                }

                if (hr == MF_E_TRANSFORM_STREAM_CHANGE)
                {
                    if (output_data.pEvents)
                        output_data.pEvents->Release();

                    if (!ConfigureOutputType())
                        return false;

                    continue;
                }

                if (FAILED(hr))
                {
                    if (output_data.pEvents)
                        output_data.pEvents->Release();

                    last_error_ =
                        "ProcessOutput failed: " +
                        std::to_string(
                            static_cast<unsigned long>(hr));

                    return false;
                }

                if (decoder_provides_samples && output_data.pSample)
                    output_sample.Attach(output_data.pSample);

                if (output_data.pEvents)
                    output_data.pEvents->Release();

                if (!output_sample)
                {
                    last_error_ = "Decoder returned no output sample";
                    return false;
                }
                if (skip_output_conversion_)
                {
                    // A newer packet is already waiting. The decoder has handed
                    // over this frame, so its reference state is intact.
                    return false;
                }
                if (frame_sink_)
                {
                    if (!layout_checked_)
                    {
                        layout_checked_ = true;
                        RefreshOutputLayout();
                    }

                    UINT32 job_matrix = MFVideoTransferMatrix_BT709;
                    UINT32 job_matrix_declared = 0;

                    if (output_type_ &&
                        SUCCEEDED(output_type_->GetUINT32(
                            MF_MT_YUV_MATRIX,
                            &job_matrix_declared)))
                    {
                        job_matrix = job_matrix_declared;
                    }

                    UINT32 job_range = MFNominalRange_16_235;
                    UINT32 job_range_declared = 0;

                    if (output_type_ &&
                        SUCCEEDED(output_type_->GetUINT32(
                            MF_MT_VIDEO_NOMINAL_RANGE,
                            &job_range_declared)))
                    {
                        job_range = job_range_declared;
                    }

                    auto job = std::make_shared<Nv12Job>();
                    job->sample = output_sample;
                    job->width = width_;
                    job->height = height_;
                    job->coded_height = coded_height_;
                    job->stride_hint = output_stride_;
                    job->full_range = job_range == MFNominalRange_0_255;
                    job->bt601 = job_matrix == MFVideoTransferMatrix_BT601;

                    frame_sink_(job);

                    // The converter thread owns this frame now.
                    bgra.clear();
                    return true;
                }
                hr = output_sample->GetBufferByIndex(
                    0, &output_buffer);

                if (FAILED(hr) || !output_buffer)
                {
                    last_error_ = "Could not get decoder output buffer";
                    return false;
                }

                BYTE *source = nullptr;
                LONG pitch = 0;

                DWORD maximum_length = 0;
                DWORD current_length = 0;

                ComPtr<IMF2DBuffer> buffer_2d;

                hr = output_buffer.As(&buffer_2d);

                bool locked_2d = false;
                bool locked_linear = false;

                if (SUCCEEDED(hr) && buffer_2d)
                {
                    DWORD contiguous_length = 0;

                    if (SUCCEEDED(
                            buffer_2d->GetContiguousLength(
                                &contiguous_length)))
                    {
                        current_length = contiguous_length;
                    }
                    else
                    {
                        output_buffer->GetCurrentLength(
                            &current_length);
                    }

                    hr = buffer_2d->Lock2D(
                        &source,
                        &pitch);

                    if (SUCCEEDED(hr))
                        locked_2d = true;
                }

                if (!locked_2d)
                {
                    source = nullptr;

                    hr = output_buffer->Lock(
                        &source,
                        &maximum_length,
                        &current_length);

                    if (FAILED(hr))
                    {
                        last_error_ = "Could not lock decoder output";
                        return false;
                    }

                    locked_linear = true;
                    pitch = output_stride_;
                }

                auto unlock_buffer = [&]()
                {
                    if (locked_2d)
                    {
                        buffer_2d->Unlock2D();
                        locked_2d = false;
                    }

                    if (locked_linear)
                    {
                        output_buffer->Unlock();
                        locked_linear = false;
                    }
                };

                if (!source)
                {
                    unlock_buffer();
                    last_error_ = "Decoder returned a null output buffer";
                    return false;
                }

                if (pitch == LONG_MIN)
                {
                    unlock_buffer();
                    last_error_ = "Invalid decoder output pitch";
                    return false;
                }

                const size_t stride = static_cast<size_t>(
                    pitch < 0 ? -pitch : pitch);

                if (stride < minimum_pitch)
                {
                    unlock_buffer();
                    last_error_ = "Decoder output pitch is too small";
                    return false;
                }
                if (!layout_checked_)
                {
                    layout_checked_ = true;
                    RefreshOutputLayout();

                    const size_t implied_rows =
                        static_cast<size_t>(current_length) * 2 / (3 * stride);

                    std::ostringstream layout_log;
                    layout_log << "MATIX VIDEO: NV12 layout pitch=" << stride
                               << " bufferBytes=" << current_length
                               << " sessionHeight=" << height_
                               << " codedHeight=" << coded_height_
                               << " impliedRows=" << implied_rows << "\n";

                    OutputDebugStringA(layout_log.str().c_str());
                }

                const size_t plane_rows = static_cast<size_t>(
                    coded_height_ > 0 ? coded_height_ : height_);

                const size_t required_size =
                    is_rgb32
                        ? stride * static_cast<size_t>(height_)
                        : stride * plane_rows * 3 / 2;

                if (current_length < required_size)
                {
                    unlock_buffer();

                    last_error_ =
                        "Decoder output buffer too small. Required=" +
                        std::to_string(required_size) +
                        " Actual=" +
                        std::to_string(current_length);

                    return false;
                }

                const size_t output_size =
                    static_cast<size_t>(width_) *
                    static_cast<size_t>(height_) * 4;

                const auto convert_start = std::chrono::steady_clock::now();

                bgra.resize(output_size);
                // --------------------------------------------------
                // RGB32 -> BGRA
                // Media Foundation RGB32 is B,G,R,X in memory.
                // Flutter PixelBufferTexture requires BGRA8888.
                // --------------------------------------------------

                if (is_rgb32)
                {
                    const size_t row_bytes =
                        static_cast<size_t>(width_) * 4;

                    for (int y = 0; y < height_; ++y)
                    {
                        const BYTE *source_row =
                            source +
                            static_cast<ptrdiff_t>(y) *
                                static_cast<ptrdiff_t>(pitch);

                        uint8_t *destination_row =
                            bgra.data() +
                            static_cast<size_t>(y) * row_bytes;

                        memcpy(
                            destination_row,
                            source_row,
                            row_bytes);

                        for (int x = 0; x < width_; ++x)
                        {
                            destination_row[static_cast<size_t>(x) * 4 + 3] = 255;
                        }
                    }

                    unlock_buffer();
                    return true;
                }

                // --------------------------------------------------
                // NV12 fallback conversion
                // --------------------------------------------------

                if (pitch <= 0)
                {
                    unlock_buffer();
                    last_error_ = "NV12 requires positive pitch";
                    return false;
                }

                const BYTE *y_plane = source;
                const size_t y_size = stride * plane_rows;

                const BYTE *uv_plane = source + y_size;

                UINT32 matrix = MFVideoTransferMatrix_BT709;

                UINT32 declared_matrix = 0;

                if (output_type_ &&
                    SUCCEEDED(output_type_->GetUINT32(
                        MF_MT_YUV_MATRIX,
                        &declared_matrix)))
                {
                    matrix = declared_matrix;
                }

                UINT32 nominal_range = MFNominalRange_16_235;

                UINT32 declared_range = 0;

                if (output_type_ &&
                    SUCCEEDED(output_type_->GetUINT32(
                        MF_MT_VIDEO_NOMINAL_RANGE,
                        &declared_range)))
                {
                    nominal_range = declared_range;
                }

                const bool full_range =
                    nominal_range == MFNominalRange_0_255;

                const bool bt601 =
                    matrix == MFVideoTransferMatrix_BT601;
                ConvertNv12ToBgra(
                    y_plane,
                    stride,
                    uv_plane,
                    stride,
                    width_,
                    height_,
                    full_range,
                    bt601,
                    bgra.data());

                unlock_buffer();
                last_convert_us_ = static_cast<uint64_t>(
                    std::chrono::duration_cast<std::chrono::microseconds>(
                        std::chrono::steady_clock::now() - convert_start)
                        .count());

                unlock_buffer();
                return true;
            }

            return false;
        }

        ComPtr<IMFTransform> transform_;
        ComPtr<IMFMediaType> input_type_;
        ComPtr<IMFMediaType> output_type_;

        GUID output_subtype_ = GUID_NULL;
        LONGLONG last_sample_time_ = -1;
        std::vector<uint8_t> sps_;
        std::vector<uint8_t> pps_;

        int width_ = 0;
        int height_ = 0;
        int output_stride_ = 0;

        bool ready_ = false;
        bool keyframe_seen_ = false;

        std::string last_error_;

        std::string decoder_name_ = "Unknown";
        bool decoder_is_hardware_ = false;
        uint64_t last_convert_us_ = 0;
        int coded_height_ = 0;
        bool layout_checked_ = false;
        bool skip_output_conversion_ = false;
        std::function<void(std::shared_ptr<Nv12Job>)> frame_sink_;
    };

} // namespace

struct MatixVideoPlugin::StreamSession
{
    std::string session_id;

    std::atomic<bool> stopped{false};
    std::atomic<bool> connected{false};

    SOCKET socket_handle = INVALID_SOCKET;
    std::mutex socket_mutex;

    std::thread worker;

    int64_t texture_id = -1;

    std::unique_ptr<flutter::TextureVariant> texture;
    std::shared_ptr<TextureState> texture_state;

    std::mutex stats_mutex;

    int width = 0;
    int height = 0;

    int64_t frames_received = 0;
    int64_t frames_decoded = 0;
    int64_t bytes_received = 0;

    int64_t last_frame_time = 0;
    int64_t last_metric_time = NowMs();

    int64_t last_received_for_fps = 0;
    int64_t last_decoded_for_fps = 0;

    double received_fps = 0;
    double decoded_fps = 0;

    std::string error;
    std::string device_name;
    std::string decoder_name = "Media Foundation";
    bool decoder_is_hardware = false;
    double avg_socket_wait_ms = 0;
    double avg_decode_ms = 0;
    double max_decode_ms = 0;
    double avg_convert_ms = 0;
    double avg_publish_ms = 0;
    int64_t frames_skipped = 0;
    int64_t frames_failed = 0;
    int64_t frames_no_output = 0;
    double ema_frame_ms = 0;
    bool audio_enabled = false;
    SOCKET audio_socket = INVALID_SOCKET;
    std::thread audio_worker;
    std::atomic<int64_t> audio_bytes{0};
    std::atomic<int64_t> audio_packets{0};
    std::string audio_codec = "none";
    double avg_skipped_frame_ms = 0;
    double avg_decode_only_ms = 0;
    void Stop()
    {
        stopped = true;
        connected = false;

        {
            std::lock_guard<std::mutex> lock(socket_mutex);

            if (socket_handle != INVALID_SOCKET)
            {
                shutdown(socket_handle, SD_BOTH);
            }

            if (audio_socket != INVALID_SOCKET)
            {
                shutdown(audio_socket, SD_BOTH);
            }
        }

        // Wait until the receiver thread finishes and cleans up.
        if (worker.joinable() &&
            worker.get_id() != std::this_thread::get_id())
        {
            worker.join();
        }

        // The video thread starts the audio thread, so join it only after
        // the video thread is gone.
        if (audio_worker.joinable() &&
            audio_worker.get_id() != std::this_thread::get_id())
        {
            audio_worker.join();
        }
    }
    bool ReceiveExact(uint8_t *destination, size_t length)
    {
        size_t received = 0;

        while (received < length)
        {
            int result = recv(
                socket_handle,
                reinterpret_cast<char *>(destination + received),
                static_cast<int>(length - received),
                0);

            if (result == 0)
            {
                SetError(
                    "SCRCPY SOCKET CLOSED: received " +
                    std::to_string(received) +
                    " of " +
                    std::to_string(length) +
                    " bytes");

                return false;
            }

            if (result == SOCKET_ERROR)
            {
                int socket_error = WSAGetLastError();

                if (socket_error == WSAEINTR)
                    continue;

                SetError(
                    "SCRCPY RECV ERROR: WSA " +
                    std::to_string(socket_error) +
                    ", received " +
                    std::to_string(received) +
                    " of " +
                    std::to_string(length) +
                    " bytes");

                return false;
            }

            received += static_cast<size_t>(result);
        }

        return true;
    }

    void RunReceiver(
        const std::string &host,
        int port,
        flutter::TextureRegistrar *registrar)
    {
        HRESULT com_result = CoInitializeEx(
            nullptr, COINIT_MULTITHREADED);

        if (FAILED(MFStartup(MF_VERSION)))
        {
            SetError("Media Foundation startup failed");

            if (SUCCEEDED(com_result))
                CoUninitialize();

            return;
        }

        if (!Connect(host, port))
        {
            CleanupReceiver(com_result);
            return;
        }
        if (stopped.load())
        {
            CleanupReceiver(com_result);
            return;
        }

        OutputDebugStringA(
            "MATIX VIDEO: Connected to scrcpy socket\n");

        // --------------------------------------------------
        // 1. Initial scrcpy stream metadata
        // --------------------------------------------------

        // --------------------------------------------------
        // 1. Initial scrcpy stream metadata
        // --------------------------------------------------

        uint8_t dummy = 0;
        uint8_t metadata[64]{};

        // Codec ID is 4 bytes.
        uint8_t codec_metadata[4]{};

        // Video session packet is 12 bytes:
        // 4 bytes flags + 4 bytes width + 4 bytes height.
        uint8_t session_metadata[12]{};

        // Forward-tunnel video socket starts with one dummy byte.
        if (!ReceiveExact(&dummy, 1))

        {
            SetError("Failed to receive scrcpy dummy byte");
            CleanupReceiver(com_result);
            return;
        }

        OutputDebugStringA(
            "MATIX VIDEO: Dummy byte received\n");
                    if (audio_enabled)
        {
            // The server accepts its sockets in order and sends device
            // metadata only after all of them are connected.
            if (ConnectAudio(host, port))
            {
                audio_worker = std::thread([this]()
                                           { RunAudioReceiver(); });
            }
        }

        // Device name is a fixed 64-byte field.
        if (!ReceiveExact(metadata, sizeof(metadata)))
        {
            SetError("Failed to receive scrcpy device metadata");
            CleanupReceiver(com_result);
            return;
        }

        device_name = std::string(
            reinterpret_cast<char *>(metadata),
            strnlen(
                reinterpret_cast<char *>(metadata),
                sizeof(metadata)));

        OutputDebugStringA(
            ("MATIX VIDEO: Device = " +
             device_name + "\n")
                .c_str());

        // Read the 4-byte codec identifier.
        if (!ReceiveExact(codec_metadata, sizeof(codec_metadata)))
        {
            SetError("Failed to receive scrcpy codec metadata");
            CleanupReceiver(com_result);
            return;
        }

        if (memcmp(codec_metadata, "h264", 4) != 0)
        {
            std::ostringstream debug;

            debug << "Unsupported scrcpy codec: "
                  << static_cast<char>(codec_metadata[0])
                  << static_cast<char>(codec_metadata[1])
                  << static_cast<char>(codec_metadata[2])
                  << static_cast<char>(codec_metadata[3]);

            SetError(debug.str());
            CleanupReceiver(com_result);
            return;
        }

        OutputDebugStringA(
            "MATIX VIDEO: H264 codec confirmed\n");

        // Read the separate 12-byte video session packet.
        if (!ReceiveExact(session_metadata, sizeof(session_metadata)))
        {
            SetError("Failed to receive initial video session metadata");
            CleanupReceiver(com_result);
            return;
        }

        // First 4 bytes are session flags.
        // Width starts at byte 4.
        // Height starts at byte 8.
        int current_width =
            static_cast<int>(ReadU32BE(session_metadata + 4));

        int current_height =
            static_cast<int>(ReadU32BE(session_metadata + 8));

        if (current_width <= 0 ||
            current_height <= 0 ||
            current_width > 8192 ||
            current_height > 8192)
        {
            std::ostringstream debug;

            debug << "Invalid scrcpy initial video dimensions"
                  << " | session flags: "
                  << std::hex
                  << ReadU32BE(session_metadata)
                  << std::dec
                  << " | width: "
                  << current_width
                  << " | height: "
                  << current_height;

            SetError(debug.str());

            CleanupReceiver(com_result);
            return;
        }

        {
            std::lock_guard<std::mutex> lock(stats_mutex);

            width = current_width;
            height = current_height;
        }

        OutputDebugStringA(
            ("MATIX VIDEO: Initial resolution = " +
             std::to_string(current_width) + "x" +
             std::to_string(current_height) + "\n")
                .c_str());

        // --------------------------------------------------
        // 2. Initialize H264 decoder
        // --------------------------------------------------

        H264Decoder decoder;
        auto converter = std::make_shared<ConverterState>();

        decoder.SetFrameSink(
            [this, converter](std::shared_ptr<Nv12Job> job)
            {
                bool replaced = false;

                {
                    std::lock_guard<std::mutex> lock(converter->mutex);
                    replaced = converter->pending != nullptr;
                    converter->pending = std::move(job);
                }

                converter->cv.notify_one();

                if (replaced)
                {
                    std::lock_guard<std::mutex> lock(stats_mutex);
                    ++frames_skipped;
                }
            });

        std::thread converter_thread(
            [this, converter, registrar]()
            {
                const HRESULT converter_com =
                    CoInitializeEx(nullptr, COINIT_MULTITHREADED);

                uint64_t window_frames = 0;
                uint64_t window_convert_us = 0;
                uint64_t window_publish_us = 0;
                uint64_t errors_logged = 0;

                for (;;)
                {
                    std::shared_ptr<Nv12Job> job;

                    {
                        std::unique_lock<std::mutex> lock(converter->mutex);

                        converter->cv.wait(lock, [&]()
                                           { return converter->quit ||
                                                    converter->pending != nullptr; });

                        if (converter->quit)
                            break;

                        job = std::move(converter->pending);
                        converter->pending.reset();
                    }

                    std::vector<uint8_t> pixels;
                    std::string convert_error;

                    const auto convert_start =
                        std::chrono::steady_clock::now();

                    const bool converted =
                        ConvertNv12Job(*job, pixels, convert_error);

                    const uint64_t convert_us = static_cast<uint64_t>(
                        std::chrono::duration_cast<std::chrono::microseconds>(
                            std::chrono::steady_clock::now() - convert_start)
                            .count());

                    if (!converted || pixels.empty())
                    {
                        {
                            std::lock_guard<std::mutex> lock(stats_mutex);
                            ++frames_failed;
                        }

                        if (errors_logged < 20)
                        {
                            ++errors_logged;

                            OutputDebugStringA(
                                ("MATIX VIDEO: Convert failed: " +
                                 convert_error + "\n")
                                    .c_str());
                        }

                        continue;
                    }

                    const int frame_width = job->width;
                    const int frame_height = job->height;

                    // Release the decoder's sample as early as possible.
                    job.reset();

                    const auto publish_start =
                        std::chrono::steady_clock::now();

                    texture_state->Publish(
                        std::move(pixels), frame_width, frame_height);

                    {
                        std::lock_guard<std::mutex> lock(stats_mutex);
                        ++frames_decoded;
                        last_frame_time = NowMs();
                    }

                    registrar->MarkTextureFrameAvailable(texture_id);

                    const uint64_t publish_us = static_cast<uint64_t>(
                        std::chrono::duration_cast<std::chrono::microseconds>(
                            std::chrono::steady_clock::now() - publish_start)
                            .count());

                    ++window_frames;
                    window_convert_us += convert_us;
                    window_publish_us += publish_us;

                    if (window_frames >= 30)
                    {
                        {
                            std::lock_guard<std::mutex> lock(stats_mutex);

                            avg_convert_ms =
                                static_cast<double>(window_convert_us) /
                                static_cast<double>(window_frames) / 1000.0;

                            avg_publish_ms =
                                static_cast<double>(window_publish_us) /
                                static_cast<double>(window_frames) / 1000.0;
                        }

                        window_frames = 0;
                        window_convert_us = 0;
                        window_publish_us = 0;
                    }
                }

                if (SUCCEEDED(converter_com))
                    CoUninitialize();
            });

        uint64_t packet_count = 0;
        uint64_t configuration_count = 0;
        uint64_t decoded_count = 0;
        uint64_t perf_frame_count = 0;
        uint64_t perf_output_count = 0;
        uint64_t perf_receive_wait_us = 0;
        uint64_t perf_decode_us = 0;
        uint64_t perf_decode_max_us = 0;

        uint64_t perf_convert_us = 0;
        uint64_t perf_publish_us = 0;
        // --------------------------------------------------
        // 3. Receive video packets
        // --------------------------------------------------
        uint64_t consecutive_skips = 0;
        double ema_full_frame_us = 0.0;
        uint64_t perf_skipped_count = 0;
        uint64_t perf_skipped_us = 0;
        uint64_t perf_full_count = 0;
        uint64_t perf_full_decode_only_us = 0;
        uint64_t decode_error_logs = 0;
        while (!stopped)
        {
            const auto packet_wait_start =
                std::chrono::steady_clock::now();
            uint8_t header[12]{};

            if (!ReceiveExact(header, sizeof(header)))
            {
                if (!stopped)
                    OutputDebugStringA(
                        "MATIX VIDEO: Failed receiving video packet header\n");

                break;
            }

            // Session metadata update
            if ((header[0] & 0x80) != 0)
            {
                int new_width =
                    static_cast<int>(ReadU32BE(header + 4));

                int new_height =
                    static_cast<int>(ReadU32BE(header + 8));

                if (new_width <= 0 ||
                    new_height <= 0 ||
                    new_width > 8192 ||
                    new_height > 8192)
                {
                    SetError("Invalid scrcpy session dimensions");
                    break;
                }

                current_width = new_width;
                current_height = new_height;

                decoder.Reset();

                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    width = current_width;
                    height = current_height;
                }

                OutputDebugStringA(
                    ("MATIX VIDEO: Resolution changed to " +
                     std::to_string(current_width) + "x" +
                     std::to_string(current_height) + "\n")
                        .c_str());

                continue;
            }

            // Frame metadata
            uint64_t pts_flags = ReadU64BE(header);

            bool configuration =
                (pts_flags & (uint64_t(1) << 62)) != 0;

            bool keyframe =
                (pts_flags & (uint64_t(1) << 61)) != 0;

            uint64_t pts =
                pts_flags & ((uint64_t(1) << 61) - 1);

            uint32_t packet_size = ReadU32BE(header + 8);

            if (packet_size == 0 ||
                packet_size > 16 * 1024 * 1024)
            {
                SetError("Invalid H.264 packet size");
                break;
            }

            std::vector<uint8_t> packet(packet_size);

            if (!ReceiveExact(packet.data(), packet.size()))
            {
                if (!stopped)
                    SetError("Incomplete H.264 packet");

                break;
            }

            ++packet_count;

            {
                std::lock_guard<std::mutex> lock(stats_mutex);

                bytes_received += packet_size;
            }

            // Log first 10 received packets
            if (packet_count <= 10)
            {
                OutputDebugStringA(
                    ("MATIX VIDEO: Packet #" +
                     std::to_string(packet_count) +
                     " bytes=" +
                     std::to_string(packet_size) +
                     " keyframe=" +
                     std::to_string(keyframe) +
                     " config=" +
                     std::to_string(configuration) +
                     "\n")
                        .c_str());
            }

            // H264 SPS/PPS configuration
            if (configuration)
            {
                ++configuration_count;

                decoder.SetConfiguration(packet);

                bool configured =
                    decoder.Configure(
                        current_width,
                        current_height);
                if (configured)
                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    decoder_name = decoder.GetDecoderName();
                    decoder_is_hardware = decoder.IsHardwareDecoder();
                }

                OutputDebugStringA(
                    ("MATIX VIDEO: Decoder configuration packet. Result=" +
                     std::to_string(configured) + "\n")
                        .c_str());

                continue;
            }
            const uint64_t packet_receive_wait_us =
                static_cast<uint64_t>(
                    std::chrono::duration_cast<std::chrono::microseconds>(
                        std::chrono::steady_clock::now() -
                        packet_wait_start)
                        .count());

            {
                std::lock_guard<std::mutex> lock(stats_mutex);

                ++frames_received;
            }

            if (!decoder.Configure(
                    current_width,
                    current_height))
            {
                SetError(
                    decoder.GetLastError().empty()
                        ? "Windows H264 decoder initialization failed"
                        : decoder.GetLastError());

                continue;
            }

            std::vector<uint8_t> decoded;

            bool newer_packet_waiting = false;

            {
                SOCKET current_socket = INVALID_SOCKET;

                {
                    std::lock_guard<std::mutex> lock(socket_mutex);
                    current_socket = socket_handle;
                }

                u_long bytes_pending = 0;

                if (current_socket != INVALID_SOCKET &&
                    ioctlsocket(current_socket, FIONREAD, &bytes_pending) == 0)
                {
                    newer_packet_waiting = bytes_pending >= 12;
                }
            }

            // Skip only when a full packet is waiting AND recent full frames
            // cost more than the frame interval, so we cannot catch up alone.
            const bool skip_this_frame =
                false && newer_packet_waiting &&
                consecutive_skips < 4 &&
                ema_full_frame_us > 14000.0;

            consecutive_skips = skip_this_frame ? consecutive_skips + 1 : 0;

            decoder.SetSkipOutputConversion(skip_this_frame);
            decoder.SetLastError();

            const auto decode_start =
                std::chrono::steady_clock::now();

            bool success = decoder.Decode(
                packet,
                keyframe,
                pts,
                decoded);

            if (skip_this_frame)
            {
                std::lock_guard<std::mutex> lock(stats_mutex);
                ++frames_skipped;
            }
            else if (!success)
            {
                const bool has_error = !decoder.GetLastError().empty();

                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    if (has_error)
                        ++frames_failed;
                    else
                        ++frames_no_output;
                }

                if (has_error && decode_error_logs < 20)
                {
                    ++decode_error_logs;

                    OutputDebugStringA(
                        ("MATIX VIDEO: Decode failed: " +
                         decoder.GetLastError() + "\n")
                            .c_str());
                }
            }

            const uint64_t decode_elapsed_us =
                static_cast<uint64_t>(
                    std::chrono::duration_cast<std::chrono::microseconds>(
                        std::chrono::steady_clock::now() -
                        decode_start)
                        .count());
            if (!skip_this_frame && success)
            {
                const double sample_us =
                    static_cast<double>(decode_elapsed_us);

                ema_full_frame_us =
                    ema_full_frame_us <= 0.0
                        ? sample_us
                        : ema_full_frame_us * 0.9 + sample_us * 0.1;
            }
            if (skip_this_frame)
            {
                ++perf_skipped_count;
                perf_skipped_us += decode_elapsed_us;
            }
            else if (success)
            {
                const uint64_t convert_us = decoder.LastConvertUs();

                ++perf_full_count;

                perf_full_decode_only_us +=
                    decode_elapsed_us > convert_us
                        ? decode_elapsed_us - convert_us
                        : 0;
            }

            ++perf_frame_count;
            perf_receive_wait_us += packet_receive_wait_us;
            perf_decode_us += decode_elapsed_us;
            perf_decode_max_us = std::max(perf_decode_max_us, decode_elapsed_us);

            if (success && !decoded.empty())
            {
                const size_t decoded_bytes = decoded.size();

                const auto publish_start =
                    std::chrono::steady_clock::now();

                texture_state->Publish(
                    std::move(decoded),
                    current_width,
                    current_height);

                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    ++frames_decoded;

                    last_frame_time = NowMs();
                }

                registrar->MarkTextureFrameAvailable(texture_id);

                const uint64_t publish_elapsed_us =
                    static_cast<uint64_t>(
                        std::chrono::duration_cast<std::chrono::microseconds>(
                            std::chrono::steady_clock::now() -
                            publish_start)
                            .count());

                ++perf_output_count;
                perf_convert_us += decoder.LastConvertUs();
                perf_publish_us += publish_elapsed_us;

                ++decoded_count;

                if (decoded_count <= 10)
                {
                    OutputDebugStringA(
                        ("MATIX VIDEO: Decoded frame #" +
                         std::to_string(decoded_count) +
                         " bytes=" +
                         std::to_string(decoded_bytes) +
                         "\n")
                            .c_str());
                }
            }

            if (perf_frame_count >= 30)
            {
                const double average_receive_ms =
                    static_cast<double>(perf_receive_wait_us) /
                    static_cast<double>(perf_frame_count) / 1000.0;

                const double average_decode_ms =
                    static_cast<double>(perf_decode_us) /
                    static_cast<double>(perf_frame_count) / 1000.0;

                const double maximum_decode_ms =
                    static_cast<double>(perf_decode_max_us) / 1000.0;

                const double average_convert_ms =
                    perf_output_count > 0
                        ? static_cast<double>(perf_convert_us) /
                              static_cast<double>(perf_output_count) / 1000.0
                        : 0.0;

                const double average_publish_ms =
                    perf_output_count > 0
                        ? static_cast<double>(perf_publish_us) /
                              static_cast<double>(perf_output_count) / 1000.0
                        : 0.0;

                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    avg_socket_wait_ms = average_receive_ms;
                    avg_decode_ms = average_decode_ms;
                    max_decode_ms = maximum_decode_ms;
                    avg_convert_ms = average_convert_ms;
                    avg_publish_ms = average_publish_ms;

                    ema_frame_ms = ema_full_frame_us / 1000.0;
                    avg_skipped_frame_ms =
                        perf_skipped_count > 0
                            ? static_cast<double>(perf_skipped_us) /
                                  static_cast<double>(perf_skipped_count) /
                                  1000.0
                            : 0.0;

                    avg_decode_only_ms =
                        perf_full_count > 0
                            ? static_cast<double>(perf_full_decode_only_us) /
                                  static_cast<double>(perf_full_count) / 1000.0
                            : 0.0;
                }

                std::ostringstream performance;

                performance
                    << "MATIX PERF: 30 frames"
                    << " | outputs=" << perf_output_count
                    << " | socket wait avg=" << average_receive_ms << " ms"
                    << " | decode+convert avg=" << average_decode_ms << " ms"
                    << " | decode max=" << maximum_decode_ms << " ms"
                    << " | convert avg=" << average_convert_ms << " ms"
                    << " | publish avg=" << average_publish_ms << " ms\n";

                OutputDebugStringA(performance.str().c_str());

                perf_frame_count = 0;
                perf_output_count = 0;
                perf_receive_wait_us = 0;
                perf_decode_us = 0;
                perf_decode_max_us = 0;
                perf_convert_us = 0;
                perf_publish_us = 0;
                perf_skipped_count = 0;
                perf_skipped_us = 0;
                perf_full_count = 0;
                perf_full_decode_only_us = 0;
            }
            if (success && !decoded.empty())
            {
                texture_state->Publish(
                    std::move(decoded),
                    current_width,
                    current_height);

                {
                    std::lock_guard<std::mutex> lock(stats_mutex);

                    ++frames_decoded;

                    last_frame_time = NowMs();
                }

                registrar->MarkTextureFrameAvailable(texture_id);

                ++decoded_count;

                if (decoded_count <= 10)
                {
                    OutputDebugStringA(
                        ("MATIX VIDEO: Decoded frame #" +
                         std::to_string(decoded_count) +
                         " bytes=" +
                         std::to_string(decoded.size()) +
                         "\n")
                            .c_str());
                }
            }
        }
        // Stop the converter thread before the decoder and Media Foundation
        // are torn down.
        {
            std::lock_guard<std::mutex> lock(converter->mutex);
            converter->quit = true;
        }

        converter->cv.notify_all();

        if (converter_thread.joinable())
            converter_thread.join();

        converter->pending.reset();
        decoder.SetFrameSink(nullptr);
        decoder.Reset();

        OutputDebugStringA(
            ("MATIX VIDEO: Receiver stopped. Packets=" +
             std::to_string(packet_count) +
             " Configurations=" +
             std::to_string(configuration_count) +
             " Decoded=" +
             std::to_string(decoded_count) +
             "\n")
                .c_str());

        CleanupReceiver(com_result);
    }
        bool ConnectAudio(const std::string &host, int port)
    {
        addrinfo hints{};
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_protocol = IPPROTO_TCP;

        addrinfo *addresses = nullptr;
        const std::string port_text = std::to_string(port);

        if (getaddrinfo(host.c_str(), port_text.c_str(),
                        &hints, &addresses) != 0 ||
            !addresses)
        {
            OutputDebugStringA("MATIX AUDIO: could not resolve address\n");
            return false;
        }

        SOCKET new_socket = socket(
            addresses->ai_family,
            addresses->ai_socktype,
            addresses->ai_protocol);

        if (new_socket == INVALID_SOCKET)
        {
            freeaddrinfo(addresses);
            OutputDebugStringA("MATIX AUDIO: could not create socket\n");
            return false;
        }

        {
            std::lock_guard<std::mutex> lock(socket_mutex);

            if (stopped.load())
            {
                closesocket(new_socket);
                freeaddrinfo(addresses);
                return false;
            }

            audio_socket = new_socket;
        }

        const int connect_result = connect(
            new_socket,
            addresses->ai_addr,
            static_cast<int>(addresses->ai_addrlen));

        freeaddrinfo(addresses);

        if (connect_result == SOCKET_ERROR)
        {
            {
                std::lock_guard<std::mutex> lock(socket_mutex);
                audio_socket = INVALID_SOCKET;
            }

            closesocket(new_socket);
            OutputDebugStringA("MATIX AUDIO: connect failed\n");
            return false;
        }

        OutputDebugStringA("MATIX AUDIO: socket connected\n");
        return true;
    }

    void RunAudioReceiver()
    {
        SOCKET sock = INVALID_SOCKET;

        {
            std::lock_guard<std::mutex> lock(socket_mutex);
            sock = audio_socket;
        }

        auto receive_exact = [&](uint8_t *destination, size_t length) -> bool
        {
            size_t received = 0;

            while (received < length && !stopped.load())
            {
                const int result = recv(
                    sock,
                    reinterpret_cast<char *>(destination + received),
                    static_cast<int>(length - received),
                    0);

                if (result <= 0)
                    return false;

                received += static_cast<size_t>(result);
            }

            return received == length;
        };

        uint8_t codec[4]{};

        if (!receive_exact(codec, sizeof(codec)))
        {
            OutputDebugStringA("MATIX AUDIO: no codec id received\n");
        }
        else
        {
            const uint32_t codec_id = ReadU32BE(codec);

            std::ostringstream codec_log;
            codec_log << "MATIX AUDIO: codec id=0x" << std::hex << codec_id
                      << std::dec << " ("
                      << (codec_id == 0x00726177u   ? "raw"
                          : codec_id == 0x6f707573u ? "opus"
                          : codec_id == 0x00616163u ? "aac"
                          : codec_id == 0u          ? "disabled by server"
                          : codec_id == 1u          ? "server error"
                                                    : "unknown")
                      << ")\n";

            OutputDebugStringA(codec_log.str().c_str());

            {
                std::lock_guard<std::mutex> lock(stats_mutex);

                audio_codec =
                    codec_id == 0x00726177u ? "raw" : "other";
            }

            if (codec_id > 1)
            {
                uint8_t header[12]{};
                std::vector<uint8_t> payload;
                uint64_t logged = 0;

                while (!stopped.load())
                {
                    if (!receive_exact(header, sizeof(header)))
                        break;

                    const uint32_t size = ReadU32BE(header + 8);

                    if (size == 0 || size > 4 * 1024 * 1024)
                    {
                        OutputDebugStringA(
                            "MATIX AUDIO: invalid packet size\n");
                        break;
                    }

                    payload.resize(size);

                    if (!receive_exact(payload.data(), payload.size()))
                        break;

                    ++audio_packets;
                    audio_bytes += static_cast<int64_t>(size);
                                        // Raw PCM packets carry no config flag (bit 62).
                    if (codec_id == 0x00726177u &&
                        (header[0] & 0x40) == 0 &&
                        IsAudioActive(session_id))
                    {
                        AudioRenderer::Instance().Push(
                            payload.data(), payload.size());
                    }

                    if (logged < 5)
                    {
                        ++logged;

                        OutputDebugStringA(
                            ("MATIX AUDIO: packet #" +
                             std::to_string(logged) +
                             " bytes=" + std::to_string(size) +
                             " flagsByte0=" +
                             std::to_string(header[0]) + "\n")
                                .c_str());
                    }
                }
            }
        }

        {
            std::lock_guard<std::mutex> lock(socket_mutex);

            if (audio_socket == sock)
                audio_socket = INVALID_SOCKET;
        }

        closesocket(sock);
        OutputDebugStringA("MATIX AUDIO: receiver stopped\n");
    }

    void SetError(const std::string &message)
    {
        std::lock_guard<std::mutex> lock(stats_mutex);
        error = message;
        connected = false;
    }

    bool Connect(const std::string &host, int port)
    {
        addrinfo hints{};
        hints.ai_family = AF_INET;
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_protocol = IPPROTO_TCP;

        addrinfo *addresses = nullptr;

        std::string port_text = std::to_string(port);

        int result = getaddrinfo(
            host.c_str(),
            port_text.c_str(),
            &hints,
            &addresses);

        if (result != 0 || !addresses)
        {
            SetError("Could not resolve forwarded TCP address");
            return false;
        }

        SOCKET new_socket = socket(
            addresses->ai_family,
            addresses->ai_socktype,
            addresses->ai_protocol);

        if (new_socket == INVALID_SOCKET)
        {
            freeaddrinfo(addresses);
            SetError("Could not create TCP socket");
            return false;
        }

        {
            std::lock_guard<std::mutex> lock(socket_mutex);

            if (stopped.load())
            {
                closesocket(new_socket);
                freeaddrinfo(addresses);
                return false;
            }

            socket_handle = new_socket;
        }

        result = connect(
            new_socket,
            addresses->ai_addr,
            static_cast<int>(addresses->ai_addrlen));

        freeaddrinfo(addresses);

        if (result == SOCKET_ERROR)
        {
            SetError("Could not connect to scrcpy video socket");
            return false;
        }

        if (stopped.load())
        {
            return false;
        }

        connected = true;
        return true;
    }

    void Run(
        const std::string &host,
        int port,
        flutter::TextureRegistrar *registrar)
    {
        worker = std::thread([this, host, port, registrar]()
                             { RunReceiver(host, port, registrar); });
    }

    void CleanupReceiver(HRESULT com_result)
    {
        connected = false;

        SOCKET socket_to_close = INVALID_SOCKET;

        {
            std::lock_guard<std::mutex> lock(socket_mutex);

            socket_to_close = socket_handle;
            socket_handle = INVALID_SOCKET;
        }

        // Only the receiver thread closes the socket.
        if (socket_to_close != INVALID_SOCKET)
        {
            closesocket(socket_to_close);
        }

        MFShutdown();

        if (SUCCEEDED(com_result))
        {
            CoUninitialize();
        }
    }

    flutter::EncodableMap Metrics()
    {
        std::lock_guard<std::mutex> lock(stats_mutex);

        int64_t now = NowMs();
        double elapsed =
            std::max(0.001, (now - last_metric_time) / 1000.0);

        received_fps =
            (frames_received - last_received_for_fps) / elapsed;

        decoded_fps =
            (frames_decoded - last_decoded_for_fps) / elapsed;

        last_metric_time = now;
        last_received_for_fps = frames_received;
        last_decoded_for_fps = frames_decoded;

        int64_t frame_age =
            last_frame_time > 0
                ? std::max<int64_t>(0, now - last_frame_time)
                : -1;

        flutter::EncodableMap result;

        result[flutter::EncodableValue("connected")] =
            flutter::EncodableValue(connected.load());

        result[flutter::EncodableValue("mapOpen")] =
            flutter::EncodableValue(false);

        result[flutter::EncodableValue("width")] =
            flutter::EncodableValue(width);

        result[flutter::EncodableValue("height")] =
            flutter::EncodableValue(height);

        result[flutter::EncodableValue("receivedFPS")] =
            flutter::EncodableValue(received_fps);

        result[flutter::EncodableValue("decodedFPS")] =
            flutter::EncodableValue(decoded_fps);

        result[flutter::EncodableValue("framesReceived")] =
            flutter::EncodableValue(frames_received);

        result[flutter::EncodableValue("framesDecoded")] =
            flutter::EncodableValue(frames_decoded);

        result[flutter::EncodableValue("bytesReceived")] =
            flutter::EncodableValue(bytes_received);

        result[flutter::EncodableValue("lastFrameAgeMs")] =
            flutter::EncodableValue(frame_age);

        result[flutter::EncodableValue("decoder")] =
            flutter::EncodableValue("Media Foundation");

        result[flutter::EncodableValue("error")] =
            flutter::EncodableValue(error);

        result[flutter::EncodableValue("deviceName")] =
            flutter::EncodableValue(device_name);
        result[flutter::EncodableValue("decoderName")] =
            flutter::EncodableValue(decoder_name);

        result[flutter::EncodableValue("decoderIsHardware")] =
            flutter::EncodableValue(decoder_is_hardware);

        result[flutter::EncodableValue("avgSocketWaitMs")] =
            flutter::EncodableValue(avg_socket_wait_ms);

        result[flutter::EncodableValue("avgDecodeMs")] =
            flutter::EncodableValue(avg_decode_ms);

        result[flutter::EncodableValue("maxDecodeMs")] =
            flutter::EncodableValue(max_decode_ms);

        result[flutter::EncodableValue("avgConvertMs")] =
            flutter::EncodableValue(avg_convert_ms);

        result[flutter::EncodableValue("avgPublishMs")] =
            flutter::EncodableValue(avg_publish_ms);
        result[flutter::EncodableValue("framesSkipped")] =
            flutter::EncodableValue(frames_skipped);
        result[flutter::EncodableValue("framesFailed")] =
            flutter::EncodableValue(frames_failed);

        result[flutter::EncodableValue("framesNoOutput")] =
            flutter::EncodableValue(frames_no_output);

        result[flutter::EncodableValue("emaFrameMs")] =
            flutter::EncodableValue(ema_frame_ms);
        result[flutter::EncodableValue("avgSkippedFrameMs")] =
            flutter::EncodableValue(avg_skipped_frame_ms);

        result[flutter::EncodableValue("avgDecodeOnlyMs")] =
            flutter::EncodableValue(avg_decode_only_ms);
                    result[flutter::EncodableValue("audioBytes")] =
            flutter::EncodableValue(audio_bytes.load());

        result[flutter::EncodableValue("audioPackets")] =
            flutter::EncodableValue(audio_packets.load());

        result[flutter::EncodableValue("audioCodec")] =
            flutter::EncodableValue(audio_codec);
                    result[flutter::EncodableValue("audioSelected")] =
            flutter::EncodableValue(IsAudioSelected(session_id));

        result[flutter::EncodableValue("audioOutputReady")] =
            flutter::EncodableValue(AudioRenderer::Instance().Ready());

        result[flutter::EncodableValue("audioPlayedBytes")] =
            flutter::EncodableValue(AudioRenderer::Instance().PlayedBytes());

        result[flutter::EncodableValue("audioOverruns")] =
            flutter::EncodableValue(AudioRenderer::Instance().Overruns());

        return result;
    }
};

MatixVideoPlugin::MatixVideoPlugin(
    flutter::BinaryMessenger *messenger,
    flutter::TextureRegistrar *texture_registrar)
    : texture_registrar_(texture_registrar)
{
    channel_ =
        std::make_unique<
            flutter::MethodChannel<flutter::EncodableValue>>(
            messenger,
            "matix_pcob/video",
            &flutter::StandardMethodCodec::GetInstance());

    channel_->SetMethodCallHandler(
        [this](
            const auto &call,
            auto result)
        {
            HandleMethodCall(call, std::move(result));
        });
}

void MatixVideoPlugin::RegisterWithRegistrar(
    flutter::BinaryMessenger *messenger,
    flutter::TextureRegistrar *texture_registrar)
{
    static bool winsock_started = false;

    if (!winsock_started)
    {
        WSADATA data{};
        if (WSAStartup(MAKEWORD(2, 2), &data) == 0)
        {
            winsock_started = true;
        }
    }

    MFStartup(MF_VERSION);
    auto plugin = std::unique_ptr<MatixVideoPlugin>(
        new MatixVideoPlugin(messenger, texture_registrar));

    // Keep the plugin alive for the lifetime of the runner.
    static std::vector<std::unique_ptr<MatixVideoPlugin>> plugins;
    plugins.push_back(std::move(plugin));
}

void MatixVideoPlugin::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue> &call,
    std::unique_ptr<
        flutter::MethodResult<flutter::EncodableValue>>
        result)
{
    const auto *arguments = std::get_if<flutter::EncodableMap>(
        call.arguments());

    auto get_string = [&](const char *key) -> std::string
    {
        if (!arguments)
            return {};

        auto it = arguments->find(flutter::EncodableValue(key));
        if (it == arguments->end())
            return {};

        auto value = std::get_if<std::string>(&it->second);
        return value ? *value : std::string();
    };

    if (call.method_name() == "startStream")
    {
        std::string session_id = get_string("sessionId");
        std::string host = get_string("host");

        int port = 0;

        if (arguments)
        {
            auto it = arguments->find(flutter::EncodableValue("port"));

            if (it != arguments->end())
            {
                if (auto value = std::get_if<int32_t>(&it->second))
                {
                    port = *value;
                }
                else if (auto value64 =
                             std::get_if<int64_t>(&it->second))
                {
                    port = static_cast<int>(*value64);
                }
            }
        }

        if (session_id.empty() || host.empty() ||
            port <= 0 || port > 65535)
        {
            result->Error(
                "BAD_ARGUMENTS",
                "startStream requires sessionId, host and port");
            return;
        }

        StopSession(session_id);

        auto session = std::make_shared<StreamSession>();
        session->session_id = session_id;
        session->texture_state = std::make_shared<TextureState>();

        auto texture_state = session->texture_state;

        session->texture =
            std::make_unique<flutter::TextureVariant>(
                flutter::PixelBufferTexture(
                    [texture_state](
                        size_t width,
                        size_t height)
                    {
                        return texture_state->CopyBuffer(width, height);
                    }));

        session->texture_id =
            texture_registrar_->RegisterTexture(
                session->texture.get());

        if (session->texture_id < 0)
        {
            result->Error(
                "TEXTURE_FAILED",
                "Flutter texture registration failed");
            return;
        }

        {
            std::lock_guard<std::mutex> lock(sessions_mutex_);
            sessions_[session_id] = session;
        }
                if (arguments)
        {
            auto audio_it = arguments->find(flutter::EncodableValue("audio"));

            if (audio_it != arguments->end())
            {
                if (auto audio_value = std::get_if<bool>(&audio_it->second))
                    session->audio_enabled = *audio_value;
            }
        }

        session->Run(host, port, texture_registrar_);

        result->Success(
            flutter::EncodableValue(session->texture_id));
        return;
    }

    if (call.method_name() == "stopStream")
    {
        std::string session_id = get_string("sessionId");

        if (session_id.empty())
        {
            result->Error("BAD_ARGUMENTS", "stopStream requires sessionId");
            return;
        }

        StopSession(session_id);
        result->Success();
        return;
    }

    if (call.method_name() == "getMetrics")
    {
        std::string session_id = get_string("sessionId");

        std::shared_ptr<StreamSession> session;

        {
            std::lock_guard<std::mutex> lock(sessions_mutex_);
            auto it = sessions_.find(session_id);

            if (it != sessions_.end())
            {
                session = it->second;
            }
        }

        if (session)
        {
            result->Success(
                flutter::EncodableValue(session->Metrics()));
        }
        else
        {
            flutter::EncodableMap empty;

            empty[flutter::EncodableValue("connected")] =
                flutter::EncodableValue(false);
            empty[flutter::EncodableValue("mapOpen")] =
                flutter::EncodableValue(false);
            empty[flutter::EncodableValue("width")] =
                flutter::EncodableValue(0);
            empty[flutter::EncodableValue("height")] =
                flutter::EncodableValue(0);
            empty[flutter::EncodableValue("receivedFPS")] =
                flutter::EncodableValue(0.0);
            empty[flutter::EncodableValue("decodedFPS")] =
                flutter::EncodableValue(0.0);
            empty[flutter::EncodableValue("framesReceived")] =
                flutter::EncodableValue(0);
            empty[flutter::EncodableValue("framesDecoded")] =
                flutter::EncodableValue(0);
            empty[flutter::EncodableValue("bytesReceived")] =
                flutter::EncodableValue(0);
            empty[flutter::EncodableValue("lastFrameAgeMs")] =
                flutter::EncodableValue(-1);
            empty[flutter::EncodableValue("decoder")] =
                flutter::EncodableValue("Media Foundation");
            empty[flutter::EncodableValue("error")] =
                flutter::EncodableValue("Stream session not found");

            result->Success(flutter::EncodableValue(empty));
        }

        return;
    }

      if (call.method_name() == "setAudioSource")
    {
        SetAudioSource(get_string("sessionId"));
        result->Success();
        return;
    }

    if (call.method_name() == "setMapDetectionEnabled")
    {
        // Accepted to preserve the Dart API. Windows OCR comes later.
        result->Success();
        return;
    }

    result->NotImplemented();
}

void MatixVideoPlugin::StopSession(
    const std::string &session_id)
{
    std::shared_ptr<StreamSession> session;

    {
        std::lock_guard<std::mutex> lock(sessions_mutex_);

        auto it = sessions_.find(session_id);
        if (it == sessions_.end())
            return;

        session = it->second;
        sessions_.erase(it);
    }

    session->Stop();
     ReleaseAudioSession(session_id);

    if (session->texture_id >= 0)
    {
        texture_registrar_->UnregisterTexture(
            session->texture_id);

        session->texture_id = -1;
    }
}
