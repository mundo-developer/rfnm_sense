function f = ntChannelFrequency(ch)
%ntChannelFrequency Center frequency of a 2.4 GHz IEEE 802.11 channel
%   F = ntChannelFrequency(CH) returns the center frequency in Hz of IEEE
%   802.11 channel CH in the 2.4 GHz ISM band,
%
%       F = (2407 + 5*CH) * 1e6,   CH = 1..13
%
%   CH may be a scalar or a vector of channel numbers; F has the same
%   size. Any channel outside 1..13 is an error.
%
%   Channel 14 (2484 MHz, Japan-only, breaks the uniform 5 MHz raster) is
%   deliberately unsupported. 5 GHz and 6 GHz channels are also
%   deliberately unsupported: the RFNM board used by this project must
%   NEVER be tuned to 5 GHz or above (doing so wedges the hardware until
%   a reboot), so this function cannot produce such a frequency.
%
%   Example:
%       f = ntChannelFrequency(5)   % 2.432e9 (known-good sensing channel)
%
%   Self-contained base-MATLAB implementation for toolbox-free use:
%   requires only core MATLAB (no WLAN/Signal Processing/Comms/DSP
%   toolboxes). Channelization per IEEE 802.11-2020, Clause 15/16 2.4 GHz
%   channel plan.

%   Toolbox-free helper for the RFNM WLAN sensing pipeline.
%   Original clean-room implementation; contains no third-party
%   toolbox-vendor code.

arguments
    ch {mustBeVector, mustBeInteger}
end

if any(ch < 1 | ch > 13)
    error("ntChannelFrequency:unsupportedChannel", ...
        "Channel must be in 1..13 (2.4 GHz band only). Channel 14 is not " + ...
        "supported, and 5/6 GHz channels are intentionally unavailable " + ...
        "because this hardware must never be tuned at or above 5 GHz.");
end

f = (2407 + 5*double(ch))*1e6;

end
