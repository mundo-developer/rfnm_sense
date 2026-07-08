function ntReleaseTest
%ntReleaseTest Self-test for the RFNM Wi-Fi CSI sensing release
%   Run ntReleaseTest from the release folder to validate the shipped
%   stack end to end using only the files in this folder (no hardware, no
%   external data). It exercises:
%     1) ntChannelFrequency values and range errors
%     2) ntResample tone accuracy, output length, zero-phase alignment,
%        row/column orientation, and the upsampling path
%     3) ntDetectPreamble / ntEstimateCSI on synthesized non-HT packets
%        (preamble + valid L-SIG) with a known offset, CFO (+18 kHz),
%        multipath h = [1;0;0.3] and AWGN, plus a negative control (a
%        preamble followed by noise where the L-SIG symbol belongs) that
%        the detector's L-SIG validation stage must reject, and a
%        search-range restriction
%     4) ntPSD tone-peak location and recovered tone power
%     5) ntPeriodogram output contract (51-by-(P-1) double in [0,1] for a
%        52-by-P input, DC row/column removed)
%     6) Presence-classifier mechanics: ntCSIFeatures / ntTrainPresenceModel
%        / ntPredictPresence train and predict on two synthetic CSI classes
%        (a static channel vs. a rapidly varying one)
%   Errors on the first failed assertion; prints PASS lines otherwise.
%
%   ntResample, ntDetectPreamble, ntEstimateCSI, ntPSD and ntPeriodogram
%   are provided here as compiled MEX; ntChannelFrequency, ntCaptureCSI,
%   ntCSIFeatures, ntTrainPresenceModel and ntPredictPresence are source.
%   The packets synthesized below come from this file's own independent
%   L-STF/L-LTF/L-SIG generator (IEEE 802.11-2020 Clause 17.3.3-17.3.5),
%   so the test cross-checks the detector/estimator conventions.

%   Test harness for the RFNM WLAN sensing release.
%   Original clean-room code; no third-party toolbox-vendor content.

fprintf('=== ntReleaseTest ===\n');
rng(42);

% ---------- 1) ntChannelFrequency --------------------------------------
assert(ntChannelFrequency(1)  == 2412e6);
assert(ntChannelFrequency(5)  == 2432e6);
assert(ntChannelFrequency(11) == 2462e6);
assert(ntChannelFrequency(13) == 2472e6);
assert(isequal(ntChannelFrequency([5 11]), [2432e6 2462e6]));
mustError(@() ntChannelFrequency(14));
mustError(@() ntChannelFrequency(0));
mustError(@() ntChannelFrequency(36));
fprintf('PASS ntChannelFrequency\n');

% ---------- 2) ntResample -----------------------------------------------
% Tone accuracy + length + zero-phase alignment, 61.44 -> 20 MHz
fsIn = 61.44e6; fsOut = 20e6; f0 = 3e6;
NxT = 614400;
xt = single(exp(1j*2*pi*f0*(0:NxT-1).'/fsIn));
yt = ntResample(xt, 125, 384);
NyT = ceil(NxT*125/384);
assert(numel(yt) == NyT, 'ntResample output length mismatch');
assert(isa(yt, 'single') && iscolumn(yt));
eRef = exp(1j*2*pi*f0*(0:NyT-1).'/fsOut);
mid = 201:NyT-200;                       % ignore edge transients
errTone = max(abs(double(yt(mid)) - eRef(mid)));
fprintf('ntResample 125/384 tone max error: %.2e\n', errTone);
assert(errTone < 0.02, 'ntResample tone error too large');

% Upsampling path (p > q), 4 -> 10 MHz
x2 = exp(1j*2*pi*1e6*(0:9999).'/4e6);
y2 = ntResample(x2, 5, 2);
Ny2 = ceil(10000*5/2);
assert(numel(y2) == Ny2);
e2 = exp(1j*2*pi*1e6*(0:Ny2-1).'/10e6);
err2 = max(abs(y2(201:end-200) - e2(201:end-200)));
fprintf('ntResample 5/2 tone max error: %.2e\n', err2);
assert(err2 < 0.02);

% Row orientation preserved
yr = ntResample(x2.', 5, 2);
assert(isrow(yr));
fprintf('PASS ntResample\n');

% ---------- 3) ntDetectPreamble / ntEstimateCSI --------------------------
fs = 20e6;
pre = [localPreamble(); localLSIG()];     % 400 samples, own generator
h = [1; 0; 0.3];                          % known multipath channel
sig = conv(pre, h);
trueStart = [5001; 25001];
cfoTrue = 18e3;
N = 40000;
x = zeros(N, 1);
for k = 1:numel(trueStart)
    x(trueStart(k):trueStart(k)+numel(sig)-1) = sig;
end
% Negative control: a preamble followed by NOISE where the L-SIG symbol
% belongs. The detector's L-SIG validation stage must reject it.
preOnly = conv(localPreamble(), h);
badStart = 15001;
x(badStart:badStart+numel(preOnly)-1) = preOnly;
x(badStart+322:badStart+401) = sqrt(mean(abs(preOnly).^2)/2) ...
    *(randn(80,1) + 1j*randn(80,1));
x = x.*exp(1j*2*pi*cfoTrue*(0:N-1).'/fs);  % receiver CFO
snrDb = 30;
pSig = mean(abs(sig).^2);
noise = sqrt(pSig/2*10^(-snrDb/10))*(randn(N, 1) + 1j*randn(N, 1));
y = x + noise;

[offs, cfos] = ntDetectPreamble(y, 1, N);
fprintf('ntDetectPreamble: %d packets, offsets [%s], CFOs [%s] Hz\n', ...
    numel(offs), strjoin(string(offs), ' '), ...
    strjoin(string(round(cfos)), ' '));
assert(numel(offs) == 2, 'expected 2 packets (L-SIG gate must drop the negative control)');
assert(all(abs(offs - badStart) > 6), 'negative control was not rejected');
for k = 1:2
    assert(abs(offs(k) - trueStart(k)) <= 2, 'timing error > 2 samples');
    assert(abs(cfos(k) - cfoTrue) < 500, 'CFO error > 500 Hz');
end

% Search-range restriction: only the second packet
offs2 = ntDetectPreamble(y, 20000, N);
assert(isscalar(offs2) && abs(offs2 - trueStart(2)) <= 2);

% CSI vs. the known channel response at the 52 used subcarriers
kmap = [39:64, 2:27].';
Href = abs(fft(h, 64));
Href = Href(kmap);
csi = ntEstimateCSI(y, offs(1), cfos(1));
assert(iscolumn(csi) && numel(csi) == 52 && ~isreal(csi));
cc = corrcoef(abs(csi), Href);
fprintf('ntEstimateCSI |CSI| vs |H| correlation: %.4f\n', cc(1, 2));
assert(cc(1, 2) > 0.99, 'CSI magnitude correlation <= 0.99');
fprintf('PASS ntDetectPreamble + ntEstimateCSI (dt=[%+d %+d] samp, dCFO=[%+.0f %+.0f] Hz)\n', ...
    offs(1)-trueStart(1), offs(2)-trueStart(2), cfos(1)-cfoTrue, cfos(2)-cfoTrue);

% ---------- 4) ntPSD ------------------------------------------------------
fT = 3e6; nfft = 1024;
xp = exp(1j*2*pi*fT*(0:2e5-1).'/fs) + 0.01*(randn(2e5,1)+1j*randn(2e5,1));
[pxxDb, fHz] = ntPSD(xp, fs, nfft);
assert(numel(pxxDb) == nfft && numel(fHz) == nfft);
[~, iPk] = max(pxxDb);
assert(abs(fHz(iPk) - fT) <= fs/nfft, 'ntPSD peak off by more than one bin');
% Tone power recovered from density x bin width should be ~0 dB
pkPow = 10*log10(sum(10.^(pxxDb(iPk-3:iPk+3)/10))*fs/nfft);
fprintf('PASS ntPSD (peak at %.3f MHz, tone power %.2f dB)\n', fHz(iPk)/1e6, pkPow);
assert(abs(pkPow) < 1);

% ---------- 5) ntPeriodogram output contract -----------------------------
magCSI = abs(randn(52, 8) + 1j*randn(52, 8));
imgNT = ntPeriodogram(magCSI);
assert(isequal(size(imgNT), [51 7]), 'ntPeriodogram must map 52-by-P to 51-by-(P-1)');
assert(isa(imgNT, 'double') && isreal(imgNT));
assert(all(isfinite(imgNT(:))), 'ntPeriodogram produced non-finite values');
assert(min(imgNT(:)) >= 0 && max(imgNT(:)) <= 1, 'ntPeriodogram not normalized to [0,1]');
fprintf('PASS ntPeriodogram (size %d-by-%d, range [%.3f, %.3f])\n', ...
    size(imgNT,1), size(imgNT,2), min(imgNT(:)), max(imgNT(:)));

% ---------- 6) Presence-classifier mechanics -----------------------------
% Two clearly separable synthetic CSI classes: a nearly static channel
% (low packet-to-packet variation) vs. a rapidly changing one. This tests
% the feature/train/predict plumbing, not sensing sensitivity.
rng(7);
nSub = 52; nPkt = 8; nCap = 24;
dataStatic = zeros(nSub, nPkt, nCap);
dataMoving = zeros(nSub, nPkt, nCap);
for c = 1:nCap
    base = (randn(nSub,1) + 1j*randn(nSub,1));      % fixed channel/capture
    dataStatic(:,:,c) = repmat(base,1,nPkt) + 0.01*(randn(nSub,nPkt)+1j*randn(nSub,nPkt));
    dataMoving(:,:,c) = randn(nSub,nPkt) + 1j*randn(nSub,nPkt); % independent packets
end

% Feature extraction sanity
[feat, names] = ntCSIFeatures(abs(dataStatic(:,:,1)));
assert(isequal(size(feat), [1 10]) && numel(names) == 10, 'ntCSIFeatures shape');
assert(all(isfinite(feat)), 'ntCSIFeatures produced non-finite features');

model = ntTrainPresenceModel(dataStatic, "no-presence", dataMoving, "presence", ...
    struct('Verbose', false, 'Seed', 1));
assert(numel(model.classNames) == 2);
assert(numel(model.w) == 10 && isscalar(model.b));
assert(isequal(size(model.mu), [1 10]) && isequal(size(model.sigma), [1 10]));
assert(model.trainAccuracy >= 0.8, 'classifier failed to separate obviously distinct classes');

% Predict a single held-out capture of each kind
baseS = randn(nSub,1) + 1j*randn(nSub,1);
csiStatic = repmat(baseS,1,nPkt) + 0.01*(randn(nSub,nPkt)+1j*randn(nSub,nPkt));
csiMoving = randn(nSub,nPkt) + 1j*randn(nSub,nPkt);
[labS, pS] = ntPredictPresence(model, csiStatic);
[labM, pM] = ntPredictPresence(model, csiMoving);
assert(iscategorical(labS) && iscategorical(labM));
assert(isscalar(pS) && pS >= 0.5 && pS <= 1 && pM >= 0.5 && pM <= 1);
assert(labS == "no-presence" && labM == "presence", ...
    'classifier mislabeled the clearly separable held-out captures');

% Batched prediction over a stack
stack = cat(3, csiStatic, csiMoving);
[labStack, pStack] = ntPredictPresence(model, stack);
assert(numel(labStack) == 2 && numel(pStack) == 2);
fprintf('PASS presence classifier (train acc %.0f%%, held-out P=[%.2f %.2f])\n', ...
    100*model.trainAccuracy, pS, pM);

fprintf('=== ntReleaseTest: ALL PASS ===\n');

end

% --------------------------------------------------------------------------
function mustError(fcn)
%mustError Assert that fcn() throws
threw = false;
try
    fcn();
catch
    threw = true;
end
assert(threw, 'expected an error');
end

% --------------------------------------------------------------------------
function pre = localPreamble()
%localPreamble Independent 320-sample non-HT preamble (L-STF + L-LTF)
%   Sequences per IEEE 802.11-2020 Clause 19.3.9 (Table 19-6 area).

% L-STF: sqrt(13/6)*(1+1j) / (-1-1j) on every 4th subcarrier
S = zeros(53, 1);                              % k = -26..26
kPlus  = [-24 -16 -4 12 16 20 24];
kMinus = [-20 -12 -8 4 8];
S(kPlus + 27)  = sqrt(13/6)*( 1 + 1j);
S(kMinus + 27) = sqrt(13/6)*(-1 - 1j);
s64 = localFreqToTime(S);                      % period-16 time symbol
lstf = [s64; s64; s64(1:32)];                  % 160 samples (8 us)

% L-LTF: +-1 sequence, DC null
Lseq = [ 1  1 -1 -1  1  1 -1  1 -1  1  1  1  1  1  1 -1 -1  1  1 -1 ...
         1 -1  1  1  1  1  0  1 -1 -1  1  1 -1  1 -1  1 -1 -1 -1 -1 ...
        -1  1  1 -1 -1  1 -1  1 -1  1  1  1  1].';
t64 = localFreqToTime(Lseq);
lltf = [t64(33:64); t64; t64];                 % GI2 + 2 symbols, 160 samples

pre = [lstf; lltf];
end

% --------------------------------------------------------------------------
function lsig = localLSIG()
%localLSIG Independent 80-sample L-SIG field (GI + symbol)
%   RATE = 6 Mbps, LENGTH = 256, even parity, zero tail, encoded with the
%   rate-1/2 K = 7 (133/171 octal) code, interleaved (N_CBPS = 48, BPSK)
%   and mapped with pilots (1,1,1,-1) at k = -21,-7,+7,+21, per IEEE
%   802.11-2020 Clause 17.3.4/17.3.5. Written independently of
%   ntDetectPreamble to cross-check its L-SIG decoder conventions.
bits = zeros(24, 1);
bits(1:4) = [1 1 0 1];                    % RATE = 6 Mbps (R1..R4)
bits(6:17) = bitget(256, 1:12);           % LENGTH, LSB first
bits(18) = mod(sum(bits(1:17)), 2);       % even parity over b0..b16

% Convolutional encoder, zero state, g0 = 133 / g1 = 171 octal
m = zeros(6, 1);
chips = zeros(48, 1);
for t = 1:24
    b = bits(t);
    chips(2*t-1) = mod(b + m(2) + m(3) + m(5) + m(6), 2);
    chips(2*t)   = mod(b + m(1) + m(2) + m(3) + m(6), 2);
    m = [b; m(1:5)];
end

% Interleaver: coded bit k goes to data position 3*mod(k,16)+floor(k/16)
k = (0:47).';
ipos = 3*mod(k, 16) + floor(k/16);
tx = zeros(48, 1);
tx(ipos + 1) = 2*chips - 1;               % BPSK: 0 -> -1, 1 -> +1

% 52 used subcarriers k = -26..26 (DC null), pilots at -21,-7,+7,+21
S = zeros(53, 1);
dataK = setdiff(-26:26, [0 -21 -7 7 21]);
S(dataK + 27) = tx;
S([-21 -7 7 21] + 27) = [1; 1; 1; -1];
sym = localFreqToTime(S);
lsig = [sym(49:64); sym];                 % 16-sample GI + 64-sample symbol
end

% --------------------------------------------------------------------------
function xt = localFreqToTime(S53)
%localFreqToTime 64-point IFFT of a k = -26..26 subcarrier sequence
X = zeros(64, 1);
X(2:27)  = S53(28:53);   % k = +1..+26
X(39:64) = S53(1:26);    % k = -26..-1
xt = ifft(X);
end
