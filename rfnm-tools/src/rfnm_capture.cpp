// rfnm_capture.cpp - Windows CLI IQ capture tool for the RFNM SDR (librfnm, USB).
//
// Usage:
//   rfnm_capture.exe --probe
//   rfnm_capture.exe --freq <Hz> --seconds <float> --out <file>
//                    [--gain <dB int, default 0>]
//                    [--rate <61440000|122880000, default 61440000>]
//                    [--path <antenna name>]
//
// stdout: LAST LINE is always a single-line JSON status object (machine parseable).
// stderr: all human-readable logging.

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <cmath>
#include <string>
#include <vector>
#include <memory>
#include <stdexcept>

#include <librfnm/device.h>
#include <librfnm/rx_stream.h>

#include <spdlog/spdlog.h>
#include <spdlog/sinks/stdout_color_sinks.h>  // also provides stderr_color_mt

// ---------------------------------------------------------------------------
// JSON helpers
// ---------------------------------------------------------------------------

static std::string json_escape(const std::string& in) {
    std::string out;
    out.reserve(in.size() + 8);
    for (unsigned char c : in) {
        switch (c) {
        case '"':  out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b";  break;
        case '\f': out += "\\f";  break;
        case '\n': out += "\\n";  break;
        case '\r': out += "\\r";  break;
        case '\t': out += "\\t";  break;
        default:
            if (c < 0x20) {
                char buf[8];
                snprintf(buf, sizeof(buf), "\\u%04x", c);
                out += buf;
            } else {
                out += (char)c;
            }
        }
    }
    return out;
}

// Print error JSON on stdout (last line) and return exit code.
static int fail(const std::string& message) {
    fprintf(stderr, "ERROR: %s\n", message.c_str());
    fflush(stderr);
    printf("{\"status\":\"error\",\"message\":\"%s\"}\n", json_escape(message).c_str());
    fflush(stdout);
    return 1;
}

// Fixed-size, possibly non-terminated char/uint8 arrays -> sanitized std::string
template <size_t N>
static std::string fixed_str(const char (&arr)[N]) {
    std::string s;
    for (size_t i = 0; i < N && arr[i] != '\0'; i++) {
        unsigned char c = (unsigned char)arr[i];
        if (c >= 0x20 && c < 0x7F) s += (char)c;
    }
    return s;
}

template <size_t N>
static std::string fixed_str(const uint8_t (&arr)[N]) {
    std::string s;
    for (size_t i = 0; i < N && arr[i] != '\0'; i++) {
        unsigned char c = arr[i];
        if (c >= 0x20 && c < 0x7F) s += (char)c;
    }
    return s;
}

static const char* failcode_str(rfnm_api_failcode c) {
    switch (c) {
    case RFNM_API_OK: return "ok";
    case RFNM_API_PROBE_FAIL: return "probe failed";
    case RFNM_API_TUNE_FAIL: return "tune failed";
    case RFNM_API_GAIN_FAIL: return "gain setting failed";
    case RFNM_API_TIMEOUT: return "timeout";
    case RFNM_API_USB_FAIL: return "USB failure";
    case RFNM_API_DQBUF_OVERFLOW: return "buffer overflow";
    case RFNM_API_NOT_SUPPORTED: return "not supported";
    case RFNM_API_SW_UPGRADE_REQUIRED: return "device firmware upgrade required";
    case RFNM_API_DQBUF_NO_DATA: return "no data (timeout waiting for samples)";
    case RFNM_API_MIN_QBUF_CNT_NOT_SATIFIED: return "min queued buffer count not satisfied";
    case RFNM_API_MIN_QBUF_QUEUE_FULL: return "buffer queue full";
    default: return "unknown error";
    }
}

// ---------------------------------------------------------------------------
// Usage
// ---------------------------------------------------------------------------

static void print_usage() {
    fprintf(stderr,
        "rfnm_capture - IQ capture tool for the RFNM SDR (RX channel 0, CF32 output)\n"
        "\n"
        "Usage:\n"
        "  rfnm_capture.exe --probe\n"
        "  rfnm_capture.exe --freq <Hz> --seconds <float> --out <file>\n"
        "                   [--gain <dB int, default 0>]\n"
        "                   [--rate <61440000|122880000, default 61440000>]\n"
        "                   [--path <antenna name, omit for device default>]\n"
        "\n"
        "Output file format: raw little-endian interleaved float32 I,Q pairs (CF32).\n"
        "The last line printed to stdout is always a single-line JSON status object.\n");
}

// ---------------------------------------------------------------------------
// Probe
// ---------------------------------------------------------------------------

static std::string hwinfo_bit_json(const rfnm_dev_hwinfo_bit& b, bool daughterboard) {
    std::string j = "{";
    j += "\"name\":\"" + json_escape(fixed_str(b.user_readable_name)) + "\"";
    j += ",\"serial\":\"" + json_escape(fixed_str(b.serial_number)) + "\"";
    j += ",\"board_id\":" + std::to_string((int)b.board_id);
    j += ",\"board_revision\":" + std::to_string((int)b.board_revision_id);
    j += ",\"temperature_c\":" + std::to_string((int)b.temperature);
    if (daughterboard) {
        j += ",\"rx_ch_cnt\":" + std::to_string((int)b.rx_ch_cnt);
        j += ",\"tx_ch_cnt\":" + std::to_string((int)b.tx_ch_cnt);
    }
    j += "}";
    return j;
}

static int do_probe() {
    std::vector<rfnm_dev_hwinfo> list;
    try {
        list = rfnm::device::find(rfnm::TRANSPORT_USB);
    } catch (const std::exception& e) {
        return fail(std::string("no RFNM device found (") + e.what() + ")");
    }

    if (list.empty()) {
        return fail("no RFNM device found on USB");
    }

    const rfnm_dev_hwinfo& hw = list[0];

    std::string j = "{\"status\":\"ok\",\"device\":{";
    j += "\"protocol_version\":" + std::to_string(hw.protocol_version);
    j += ",\"motherboard\":" + hwinfo_bit_json(hw.motherboard, false);
    j += ",\"daughterboards\":[";
    int rx_total = 0, tx_total = 0;
    for (int i = 0; i < 2; i++) {
        if (i) j += ",";
        if (hw.daughterboard[i].board_id) {
            j += hwinfo_bit_json(hw.daughterboard[i], true);
            rx_total += hw.daughterboard[i].rx_ch_cnt;
            tx_total += hw.daughterboard[i].tx_ch_cnt;
        } else {
            j += "null";
        }
    }
    j += "]";
    j += ",\"rx_channels\":" + std::to_string(rx_total);
    j += ",\"tx_channels\":" + std::to_string(tx_total);
    j += ",\"dcs_clk\":" + std::to_string((unsigned long long)hw.clock.dcs_clk);
    j += ",\"devices_found\":" + std::to_string(list.size());
    j += "}}";

    fprintf(stderr, "Found %zu RFNM device(s). Motherboard: %s\n",
            list.size(), fixed_str(hw.motherboard.user_readable_name).c_str());
    fflush(stderr);
    printf("%s\n", j.c_str());
    fflush(stdout);
    return 0;
}

// ---------------------------------------------------------------------------
// Capture
// ---------------------------------------------------------------------------

struct capture_args {
    int64_t freq = 0;
    double seconds = 0.0;
    std::string out;
    int gain = 0;
    int64_t rate = 61440000;
    std::string path;   // empty = device default
};

static int do_capture(const capture_args& a) {
    // Open output file first so we fail early on a bad path.
    FILE* f = fopen(a.out.c_str(), "wb");
    if (!f) {
        return fail("cannot open output file for writing: " + a.out);
    }

    std::unique_ptr<rfnm::device> dev;
    try {
        dev.reset(new rfnm::device(rfnm::TRANSPORT_USB));
    } catch (const std::exception& e) {
        fclose(f);
        remove(a.out.c_str());
        return fail(std::string("no RFNM device found (") + e.what() + ")");
    }

    rfnm_api_failcode ret;
    size_t bufsize = 0;
    int exit_code = 0;
    int64_t target_samples = 0;
    int64_t total_samples = 0;
    std::vector<float> chunk;
    std::string err;
    uint64_t timestamp_ns = 0;
    const size_t CHUNK_ELEMS = 1 << 18;  // 256k complex samples per read (~2 MB)
    std::unique_ptr<rfnm::rx_stream> stream;

    try {
        if (dev->get_rx_channel_count() < 1) {
            err = "device reports no RX channels";
            goto done;
        }

        // CF32 stream format
        ret = dev->set_stream_format(rfnm::STREAM_FORMAT_CF32, &bufsize);
        if (ret != RFNM_API_OK) {
            err = std::string("set_stream_format failed: ") + failcode_str(ret);
            goto done;
        }

        // Sample rate: ADC native 122.88 MSPS; n=1 -> 122.88e6, n=2 -> 61.44e6
        {
            int16_t n = (a.rate == 122880000) ? 1 : 2;
            ret = dev->set_rx_channel_samp_freq_div(0, 1, n, false);
            if (ret != RFNM_API_OK) {
                err = std::string("set_rx_channel_samp_freq_div failed: ") + failcode_str(ret);
                goto done;
            }
        }

        ret = dev->set_rx_channel_freq(0, a.freq, false);
        if (ret != RFNM_API_OK) {
            err = std::string("set_rx_channel_freq failed: ") + failcode_str(ret);
            goto done;
        }

        ret = dev->set_rx_channel_gain(0, (int8_t)a.gain, false);
        if (ret != RFNM_API_OK) {
            err = std::string("set_rx_channel_gain failed: ") + failcode_str(ret);
            goto done;
        }

        if (!a.path.empty()) {
            enum rfnm_rf_path p = rfnm::device::string_to_rf_path(a.path);
            ret = dev->set_rx_channel_path(0, p, false);
            if (ret != RFNM_API_OK) {
                err = std::string("set_rx_channel_path failed: ") + failcode_str(ret);
                goto done;
            }
            fprintf(stderr, "RF path requested: %s -> %s\n", a.path.c_str(),
                    rfnm::device::rf_path_to_string(p).c_str());
        }

        // High-level RX stream on channel 0. start() activates the channel and
        // applies all staged settings (freq/gain/rate/path) in one transaction.
        stream.reset(new rfnm::rx_stream(*dev, rfnm::CH0));
        stream->set_auto_dc_offset(true);

        ret = stream->start();
        if (ret != RFNM_API_OK) {
            err = std::string("failed to start RX stream (apply settings): ") + failcode_str(ret);
            goto done;
        }

        target_samples = (int64_t)std::llround(a.seconds * (double)a.rate);
        if (target_samples < 1) target_samples = 1;

        fprintf(stderr, "Capturing %lld samples at %lld S/s, freq %lld Hz, gain %d dB...\n",
                (long long)target_samples, (long long)a.rate, (long long)a.freq, a.gain);
        fflush(stderr);

        chunk.resize(CHUNK_ELEMS * 2);  // I,Q per element

        while (total_samples < target_samples) {
            size_t want = (size_t)std::min<int64_t>(CHUNK_ELEMS, target_samples - total_samples);
            size_t got = 0;
            void* buffs[1] = { chunk.data() };

            ret = stream->read(buffs, want, got, timestamp_ns, 1000000);

            if (got > 0) {
                size_t written = fwrite(chunk.data(), sizeof(float) * 2, got, f);
                if (written != got) {
                    err = "short write to output file (disk full?)";
                    goto done;
                }
                total_samples += (int64_t)got;
            }

            if (ret != RFNM_API_OK) {
                err = std::string("stream read failed after ") + std::to_string(total_samples)
                    + " samples: " + failcode_str(ret);
                goto done;
            }
        }

        fprintf(stderr, "Capture complete: %lld samples written.\n", (long long)total_samples);
        fflush(stderr);
    } catch (const std::exception& e) {
        err = std::string("exception during capture: ") + e.what();
    }

done:
    if (stream) {
        try { stream->stop(); } catch (...) {}
        stream.reset();
    }
    fclose(f);

    if (!err.empty()) {
        remove(a.out.c_str());
        return fail(err);
    }

    printf("{\"status\":\"ok\",\"sample_rate\":%lld,\"samples\":%lld,\"format\":\"cf32\",\"freq\":%lld,\"file\":\"%s\"}\n",
           (long long)a.rate, (long long)total_samples, (long long)a.freq,
           json_escape(a.out).c_str());
    fflush(stdout);
    return exit_code;
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

int main(int argc, char** argv) {
    // All librfnm/spdlog logging must go to stderr; stdout is machine-parseable.
    try {
        auto logger = spdlog::stderr_color_mt("rfnm_capture");
        spdlog::set_default_logger(logger);
        spdlog::set_level(spdlog::level::info);
    } catch (...) {
        // logging setup failure is non-fatal
    }

    if (argc < 2) {
        print_usage();
        return fail("no arguments given; see usage on stderr");
    }

    bool probe = false;
    capture_args a;
    bool have_freq = false, have_seconds = false, have_out = false;

    for (int i = 1; i < argc; i++) {
        std::string arg = argv[i];
        auto need_value = [&](const char* name) -> const char* {
            if (i + 1 >= argc) {
                print_usage();
                return nullptr;
            }
            return argv[++i];
        };

        if (arg == "--probe") {
            probe = true;
        } else if (arg == "--freq") {
            const char* v = need_value("--freq");
            if (!v) return fail("missing value for --freq");
            a.freq = (int64_t)strtod(v, nullptr);  // allow 2.412e9 style
            have_freq = true;
        } else if (arg == "--seconds") {
            const char* v = need_value("--seconds");
            if (!v) return fail("missing value for --seconds");
            a.seconds = strtod(v, nullptr);
            have_seconds = true;
        } else if (arg == "--out") {
            const char* v = need_value("--out");
            if (!v) return fail("missing value for --out");
            a.out = v;
            have_out = true;
        } else if (arg == "--gain") {
            const char* v = need_value("--gain");
            if (!v) return fail("missing value for --gain");
            a.gain = atoi(v);
        } else if (arg == "--rate") {
            const char* v = need_value("--rate");
            if (!v) return fail("missing value for --rate");
            a.rate = (int64_t)strtod(v, nullptr);
        } else if (arg == "--path") {
            const char* v = need_value("--path");
            if (!v) return fail("missing value for --path");
            a.path = v;
        } else if (arg == "--help" || arg == "-h" || arg == "/?") {
            print_usage();
            return fail("help requested");
        } else {
            print_usage();
            return fail("unknown argument: " + arg);
        }
    }

    if (probe) {
        return do_probe();
    }

    if (!have_freq || !have_seconds || !have_out) {
        print_usage();
        return fail("missing required argument(s): need --freq, --seconds and --out (or --probe)");
    }
    if (a.freq <= 0) {
        return fail("--freq must be a positive frequency in Hz");
    }
    if (!(a.seconds > 0.0) || a.seconds > 3600.0) {
        return fail("--seconds must be > 0 and <= 3600");
    }
    if (a.rate != 61440000 && a.rate != 122880000) {
        return fail("--rate must be 61440000 or 122880000");
    }
    if (a.gain < -128 || a.gain > 127) {
        return fail("--gain out of range (must fit int8 dB value)");
    }

    return do_capture(a);
}
