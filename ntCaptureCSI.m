function [csi, timestamp] = ntCaptureCSI(rx, captureDuration, numPackets)
%ntCaptureCSI Capture over the air and extract one CSI column per segment
%   [CSI, TIMESTAMP] = ntCaptureCSI(RX, CAPTUREDURATION, NUMPACKETS)
%   requests CAPTUREDURATION of complex baseband from the receiver object
%   RX (for example hRFNMReceiver: any object whose capture method
%   returns a complex column vector at RX.SampleRate together with a
%   datetime), brings the waveform to the 20 MHz IEEE 802.11 non-HT
%   processing rate, divides it into NUMPACKETS equal contiguous time
%   segments, and estimates the channel state information of the first
%   non-HT (20 MHz) OFDM packet whose L-STF begins inside each segment.
%
%   CAPTUREDURATION is a duration, or a numeric scalar interpreted as
%   seconds.
%
%   CSI is 52-by-K complex of class RX.OutputDataType (single when the
%   receiver does not declare one). Columns follow segment order;
%   segments in which no packet is detected are dropped, so K can be
%   less than NUMPACKETS. Each column is the L-LTF channel estimate at
%   the 52 used data/pilot subcarriers ordered low-to-high frequency
%   (k = -26..-1 then k = +1..+26, DC excluded) as produced by
%   ntEstimateCSI - the same layout as the toolbox-based captureCSIRFNM
%   pipeline, so the output feeds csi2periodogram and the trained
%   sensing network unchanged.
%
%   TIMESTAMP is the datetime at which the capture was requested.
%
%   Only the packet START position is confined to a segment: a packet
%   beginning near a segment boundary may run past it and is credited to
%   the segment it starts in. Anchoring one extraction per time slice
%   keeps the packet axis of a 52-by-K CSI image spanning the full
%   capture duration instead of one burst of closely spaced packets.
%
%   Example:
%       rx = hRFNMReceiver(Gain=40, ...
%           CenterFrequency=ntChannelFrequency(5), ...
%           UseToolboxResample=false);
%       [csi, ts] = ntCaptureCSI(rx, milliseconds(900), 8);
%
%   Self-contained base-MATLAB implementation for toolbox-free use:
%   requires only core MATLAB plus the nt* helpers (ntDetectPreamble,
%   ntEstimateCSI, ntResample) - no WLAN, Signal Processing, Comms, DSP,
%   or other toolboxes.
%
%   See also ntDetectPreamble, ntEstimateCSI, ntChannelFrequency,
%   hRFNMReceiver.

%   Toolbox-free helper for the RFNM WLAN sensing pipeline.
%   Original clean-room implementation; contains no third-party
%   toolbox-vendor code.

arguments
    rx (1,1)
    captureDuration (1,1)
    numPackets (1,1) double {mustBeInteger, mustBePositive}
end

if isduration(captureDuration)
    requested = captureDuration;
else
    validateattributes(captureDuration, {'numeric'}, ...
        {'scalar','real','positive','finite'}, mfilename, 'captureDuration');
    requested = seconds(double(captureDuration));
end

% Capture. Dot syntax keeps static dependency analysis from resolving
% the method name "capture" against unrelated functions on the path.
[y, timestamp] = rx.capture(requested);

% Bring the waveform to the 20 MHz non-HT processing rate
fs20 = 20e6;
fsRx = double(rx.SampleRate);
y = y(:);
if fsRx ~= fs20
    [p, q] = rat(fs20/fsRx, 1e-9);
    y = ntResample(y, p, q);
end
numSamples = numel(y);

outType = "single";
try
    outType = string(rx.OutputDataType);
catch
    % Receiver exposes no OutputDataType; keep the single default.
end

% One detection pass over the whole waveform: 1-based L-STF start
% indices plus the CFO present in each detected packet
[offsets, cfos] = ntDetectPreamble(y);

% NUMPACKETS equal contiguous segments. segBounds are 0-based sample
% offsets, so segment k owns the 1-based start-index range
% segBounds(k)+1 .. segBounds(k+1).
segBounds = round(linspace(0, numSamples, numPackets + 1));

csi = zeros(52, numPackets, outType);
filled = false(1, numPackets);
for k = 1:numPackets
    hit = find(offsets > segBounds(k) & offsets <= segBounds(k+1), 1, "first");
    if isempty(hit)
        continue
    end
    csi(:, k) = cast(ntEstimateCSI(y, offsets(hit), cfos(hit)), outType);
    filled(k) = true;
end

% Drop segments that yielded no packet so the caller can detect an
% under-filled capture from size(csi,2) and retry.
csi = csi(:, filled);
if isreal(csi)
    csi = complex(csi);
end

end
