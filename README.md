# RFNM Wi-Fi Sensing Toolkit for MATLAB

**v1.0.0** — turn an [RFNM](https://rfnm.io) SDR into a 2.4 GHz Wi-Fi CSI
sensing instrument: capture IQ over USB 3, detect 802.11 OFDM packets, estimate
per-packet channel state, and classify **human presence / motion** from it.

Runs on **base MATLAB** — no add-on toolboxes. The five DSP kernels ship as
compiled MEX; everything else is readable MATLAB source. Drive it from a
one-window **GUI** (`WirelessSensingApp`) or from scripts (see Quickstart).

## Requirements

- **Windows x64**, **MATLAB R2024b+** (base MATLAB only).
- An **RFNM SDR** with a 2.4 GHz daughterboard (developed on Lime), over **USB 3.0**.

No hardware is needed for the offline self-test.

## Install

```matlab
addpath('C:\path\to\rfnm-wifi-sensing-v1.0.0')
ntReleaseTest        % offline check → "=== ntReleaseTest: ALL PASS ==="
```

**Before using the radio, build the capture tool.** It is not shipped (no
third-party binaries are included). Clone librfnm and follow
[`rfnm-tools/README.md`](rfnm-tools/README.md):

```bash
git clone https://github.com/rfnm/librfnm
```

`hRFNMReceiver` looks for the built `rfnm-tools/rfnm_capture.exe` next to itself.

## ⚠️ 2.4 GHz ONLY

**Never tune this radio to 5 GHz or above.** With the Lime daughterboard,
tuning ≥ ~3.5 GHz wedges the SDR until the board reboots. Always construct
`hRFNMReceiver` with an explicit 2.4 GHz `CenterFrequency` via
`ntChannelFrequency(ch)` — its built-in default is 5.18 GHz. The API and GUI
only expose channels 1–13, so normal use is safe.

Recover a wedged board by power-cycling, or:
`ssh root@192.168.1.14 "nohup /sbin/reboot >/dev/null 2>&1 &"`

## Hardware setup

1. Boot the radio's **eMMC stock firmware** (an SD dev image lacks the USB gadget).
2. Connect over **USB 3.0** (SS port + cable). Ethernet/SSH is management only.
3. Attach a **2.4 GHz antenna** to the daughterboard RX port.
4. Bind the **WinUSB** driver with [Zadig](https://zadig.akeo.ie/) if a probe
   can't open the device (select the RFNM vendor interface → WinUSB).
5. Verify: `rfnm-tools\rfnm_capture.exe --probe` or `hRFNMReceiver.isConnected()`.

> The **first capture after boot takes ~60–80 s**; later captures are fast.

## GUI

For a no-code workflow, launch the one-window control panel:

```matlab
app = WirelessSensingApp;
```

From it you can, in one window: connect / probe / reboot the radio, set channel
and gain, **scan the band** for the busiest channel, run single captures with
live PSD / CSI / periodogram plots, and record **checkpointed** presence /
no-presence datasets. It opens even with no radio attached (hardware actions
just log a message). Every button is also a public method (`onProbe`, `onScan`,
`onSingleCapture`, `onStartDataset`, …), so the same workflow can be scripted.

## Quickstart

Channel 5 (2432 MHz) at gain 40 is a good default. Pick a **busy** channel —
motion only shows against real Wi-Fi traffic.

```matlab
% Build a receiver (2.4 GHz only)
rx = hRFNMReceiver(CenterFrequency = ntChannelFrequency(5), Gain = 40, ...
                   SampleRate = 20e6, UseToolboxResample = false);

% Single capture: IQ, spectrum, one CSI image
[iq, t]      = capture(rx, milliseconds(900));      % complex column @ 20 MHz
[pxxDb, fHz] = ntPSD(double(iq), rx.SampleRate, 1024);
csi          = ntCaptureCSI(rx, milliseconds(900), 8);   % 52×K complex CSI
img          = ntPeriodogram(abs(csi));                  % 51×(K-1) image

% Record two classes in the SAME room/antenna/channel/gain.
% "presence" = person moving continuously; "no-presence" = empty room.
[d0, l0] = recordClass(rx, "no-presence", 50, 8, milliseconds(900));
[d1, l1] = recordClass(rx, "presence",    50, 8, milliseconds(900));

% Train + predict
model = ntTrainPresenceModel(d0, l0, d1, l1);   % prints train + holdout accuracy
csi   = ntCaptureCSI(rx, milliseconds(900), 8);
[label, prob] = ntPredictPresence(model, csi)

function [data, labels, ts] = recordClass(rx, label, n, nPkt, dur)
    data = zeros(52, nPkt, n, 'single'); ts = NaT(n,1); kept = 0;
    for i = 1:n
        [csi, t] = ntCaptureCSI(rx, dur, nPkt);
        if size(csi,2) < nPkt, continue, end     % skip under-filled
        kept = kept+1; data(:,:,kept) = csi; ts(kept) = t;
    end
    data = data(:,:,1:kept); ts = ts(1:kept);
    labels = repmat(categorical(string(label)), kept, 1);
end
```

## API

| Function | Description |
|---|---|
| `ntChannelFrequency(ch)` | Center freq (Hz) of 2.4 GHz channel `ch` (1–13). |
| `ntResample(x,p,q)` | Rational `p/q` resampler. *(MEX)* |
| `ntDetectPreamble(y20[,a,b])` | Non-HT OFDM packet starts + CFOs. *(MEX)* |
| `ntEstimateCSI(y20,offset,cfoHz)` | 52-subcarrier L-LTF channel estimate. *(MEX)* |
| `ntPSD(x,fs,nfft)` | Welch PSD in dB. *(MEX)* |
| `ntPeriodogram(csiMag)` | 2-D periodogram image (52×P → 51×(P-1)). *(MEX)* |
| `ntCaptureCSI(rx,dur,nPkt)` | Capture, one CSI column per time segment. |
| `ntTrainPresenceModel / ntPredictPresence` | Logistic presence classifier. |
| `hRFNMReceiver` | Radio class: `capture`, `probe`, `isConnected`. |
| `WirelessSensingApp` | GUI for the whole workflow. |
| `ntReleaseTest` | Offline self-test. |

CSI convention: 52 subcarriers low-to-high, `k = -26..-1, +1..+26` (no DC), one
column per packet.

## Troubleshooting

- **Probe fails** — check eMMC firmware, USB 3.0, WinUSB (Zadig), and that no
  other app holds the device; read the `--probe` stderr log.
- **Every capture fails after retuning** — you tuned ≥ ~3.5 GHz and wedged the
  board. Reboot it; stay at 2.4 GHz.
- **Few/no packets** — pick a busy channel; adjust gain around 40.
- **`shortCapture` warnings** — USB bandwidth issue (2.0 link / weak cable / hub).
- **Tool not found** — build `rfnm_capture.exe` (see `rfnm-tools/README.md`) or
  set `hRFNMReceiver.ExecutablePath`.

## License

No license is granted; all rights reserved by the author. See `NOTICE.md` for
third-party build dependencies (librfnm, libusb) and their terms.
