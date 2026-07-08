# rfnm-tools

Source for the command-line IQ capture tool that `hRFNMReceiver` uses to stream
from the RFNM SDR. **The compiled `rfnm_capture.exe` is also shipped** — to build it
from the source here (see [Build](#build) below) and it will appear in this
folder, where `hRFNMReceiver` looks for it. After building, `hRFNMReceiver`
invokes it once per capture; you normally do not run it by hand except to check
the link with `--probe`.

## Files

- `src/rfnm_capture.cpp` — the tool's source. Build this into
  `rfnm_capture.exe` in this folder.
- `README.md` — this file.

After you build, this folder will also contain:

- `rfnm_capture.exe` — the capture tool you compiled. Streams RX channel 0 from
  the RFNM over USB and writes raw little-endian interleaved float32 I,Q (CF32).
- `libusb-1.0.dll` — USB backend the tool loads at runtime (LGPL-2.1; obtained
  when you build). Must sit next to the exe.

## Usage

```
rfnm_capture.exe --probe
rfnm_capture.exe --freq <Hz> --seconds <float> --out <file>
                 [--gain <dB int, default 0>]
                 [--rate <61440000|122880000, default 61440000>]
                 [--path <antenna name, omit for device default>]
```

The **last** line printed to stdout is always single-line JSON:

- success: `{"status":"ok","sample_rate":...,"samples":...,"format":"cf32","freq":...,"file":"..."}`
- failure: `{"status":"error","message":"..."}` with a nonzero exit code

All human-readable logging goes to stderr.

Example (2 s of 2.4 GHz channel 1 at 61.44 Msps, gain 30):

```
rfnm_capture.exe --freq 2412000000 --seconds 2.0 --out ch1.cf32 --gain 30
```

Read the result in MATLAB:

```matlab
f = fopen('ch1.cf32','rb');
x = fread(f, [2 Inf], 'float32'); fclose(f);
iq = complex(x(1,:), x(2,:)).';
```

> **Keep tuning at 2.4 GHz only.** With the fitted daughterboard, tuning at or
> above ~3.5 GHz wedges the board until it reboots (see the main `../README.md`).

## Windows driver (WinUSB)

The tool reaches the radio through libusb, which on Windows requires the device
to be bound to the generic **WinUSB** driver:

1. Plug the RFNM into a **USB 3.0** (SuperSpeed) port — USB 2.0 is rejected.
2. Re-run `rfnm_capture.exe --probe`.

Notes: auto DC-offset correction is enabled on the stream; `--gain` is applied
as an int8 dB value (valid range depends on the daughterboard); 122.88 Msps CF32
is ~983 MB/s to disk, so prefer 61.44 Msps unless you have a fast NVMe target
and USB headroom.

## Build

`rfnm_capture.exe` is **shipped** — to build it from `src/rfnm_capture.cpp`,
a single-translation-unit C++17 program. This build was developed for 64-bit
Windows with the winlibs MinGW-w64 (UCRT) `g++`. It links against:

- **librfnm** (https://github.com/rfnm/librfnm) — RFNM device + USB transport.
  The tool's core dependency; its headers and sources are required to build.
  **Not included here**. 
- **libusb 1.0** (https://libusb.info) — USB backend under librfnm. You obtain
  it during the build; place the resulting `libusb-1.0.dll` next to the exe.
- **spdlog** (https://github.com/gabime/spdlog, header-only, MIT) — logging to
  stderr. Build-time only.

### Build steps

**Clone librfnm first** — it is required to compile:

```bash
# 1. Clone the RFNM driver library (required dependency)
git clone https://github.com/rfnm/librfnm

# 2. Obtain matching libusb-1.0 (headers + import lib) and spdlog (header-only)
#    from https://libusb.info and https://github.com/gabime/spdlog

# 3. Compile src/rfnm_capture.cpp against librfnm's device.cpp + rx_stream.cpp
#    with a MinGW-w64 UCRT g++, e.g.:
g++ -O2 -std=c++17 -DNDEBUG \
    -I librfnm/include -I <spdlog>/include -I <libusb>/include \
    src/rfnm_capture.cpp librfnm/src/device.cpp librfnm/src/rx_stream.cpp \
    <libusb>/libusb-1.0.imp.a \
    -static -static-libgcc -static-libstdc++ \
    -o rfnm_capture.exe

# 4. Place libusb-1.0.dll next to the resulting rfnm_capture.exe
```

Adjust the `<spdlog>`, `<libusb>` include paths and the libusb import-library
name to your environment. On other platforms, build librfnm per its own
instructions and link `src/rfnm_capture.cpp` against it the same way.
