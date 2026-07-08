function [feat, names] = ntCSIFeatures(csiMag)
%ntCSIFeatures Statistical sensing features from one CSI magnitude capture
%   FEAT = ntCSIFeatures(CSIMAG) computes a 1-by-10 row vector of
%   presence-sensing features from CSIMAG, a subcarriers-by-packets CSI
%   magnitude array (e.g. 52-by-8: one column per detected packet, rows
%   ordered low-to-high frequency, k = -26..-1, +1..+26).
%
%   The CSI magnitude is first normalized by its per-capture median so
%   absolute receiver gain cancels. Features (in order):
%     1  periodogramCenterEnergyRatio - fraction of ntPeriodogram image
%        energy in the low spatial+temporal frequency center region.
%        Static channels concentrate energy there; motion spreads it.
%     2  periodogramEntropy - normalized (0..1) entropy of the
%        periodogram energy distribution.
%     3  meanTemporalStd - mean over subcarriers of the per-subcarrier
%        std across packets.
%     4  maxTemporalStd - max over subcarriers of the same std.
%     5  meanCorrelationDrop - mean of (1 - r) where r is the
%        correlation coefficient between consecutive packets' CSI.
%     6  subcarrierFlatness - geometric/arithmetic mean ratio of the
%        time-averaged subcarrier profile (1 = flat).
%     7  meanTemporalDiff - mean absolute packet-to-packet difference.
%     8  packetPowerCoV - coefficient of variation of per-packet mean
%        power.
%     9  temporalHighFreqRatio - periodogram energy outside the central
%        temporal-frequency band.
%     10 spatialHighFreqRatio - periodogram energy outside the central
%        spatial-frequency band.
%
%   [FEAT, NAMES] = ntCSIFeatures(...) also returns the feature names as
%   a 1-by-10 string array.
%
%   Self-contained base-MATLAB implementation for toolbox-free use:
%   requires only core MATLAB (no WLAN/Signal Processing/Statistics/Deep
%   Learning toolboxes). Uses ntPeriodogram (also toolbox-free).

%   Toolbox-free helper for the RFNM WLAN sensing pipeline.
%   Original clean-room implementation; contains no third-party
%   toolbox-vendor code.

arguments
    csiMag (:,:) {mustBeNumeric, mustBeReal}
end

[nSub, nPkt] = size(csiMag);
if nSub < 4 || nPkt < 2
    error("ntCSIFeatures:inputTooSmall", ...
        "Need at least 4 subcarriers and 2 packets, got %d-by-%d.", ...
        nSub, nPkt);
end

X = double(csiMag);
e0 = 1e-12;

% Per-capture gain normalization: divide by the median magnitude
med = median(X(:));
if ~isfinite(med) || med <= 0
    med = 1;
end
Xn = X./med;

% ---- Periodogram-domain features -------------------------------------
img = ntPeriodogram(Xn);                 % (nSub-1)-by-(nPkt-1), in [0,1]
E = img.^2;                              % energy image
tot = sum(E(:));
[nR, nC] = size(E);
rows = localCenterBand(nR);              % low spatial-frequency rows
cols = localCenterBand(nC);              % low temporal-frequency cols
if tot > 0
    fCenter = sum(E(rows, cols), 'all')/tot;
    p = E(:)/tot;
    fEntropy = -sum(p.*log(p + (p == 0)))/log(max(numel(p), 2));
    fTempHF = 1 - sum(E(:, cols), 'all')/tot;
    fSpatHF = 1 - sum(E(rows, :), 'all')/tot;
else                                     % degenerate (constant) capture
    fCenter = 0; fEntropy = 0; fTempHF = 0; fSpatHF = 0;
end

% ---- Direct CSI statistics --------------------------------------------
s = std(Xn, 0, 2);                       % per-subcarrier temporal std
fMeanStd = mean(s);
fMaxStd = max(s);

r = zeros(nPkt - 1, 1);                  % successive packet correlation
for k = 1:nPkt-1
    C = corrcoef(Xn(:, k), Xn(:, k+1));
    rk = C(1, 2);
    if ~isfinite(rk)
        rk = 1;                          % constant packets: no decorrelation
    end
    r(k) = rk;
end
fCorrDrop = mean(1 - r);

prof = mean(Xn, 2);                      % time-averaged subcarrier profile
fFlat = exp(mean(log(abs(prof) + e0)))/(mean(abs(prof)) + e0);

fTempDiff = mean(abs(diff(Xn, 1, 2)), 'all');

pw = mean(Xn.^2, 1);                     % per-packet mean power
fPowCoV = std(pw)/(mean(pw) + e0);

feat = [fCenter, fEntropy, fMeanStd, fMaxStd, fCorrDrop, ...
        fFlat, fTempDiff, fPowCoV, fTempHF, fSpatHF];
names = ["periodogramCenterEnergyRatio", "periodogramEntropy", ...
         "meanTemporalStd", "maxTemporalStd", "meanCorrelationDrop", ...
         "subcarrierFlatness", "meanTemporalDiff", "packetPowerCoV", ...
         "temporalHighFreqRatio", "spatialHighFreqRatio"];

end

% --------------------------------------------------------------------------
function idx = localCenterBand(n)
%localCenterBand Indices of the central (low-frequency) band of length n
%   The band spans the center index +- ceil(n/8), clipped to 1..n. For the
%   DC-removed periodogram the lowest frequencies sit around (n+1)/2.
c = (n + 1)/2;
d = ceil(n/8);
idx = max(1, floor(c - d)):min(n, ceil(c + d));
end
