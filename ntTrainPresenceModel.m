function model = ntTrainPresenceModel(dataA, labelA, dataB, labelB, opts)
%ntTrainPresenceModel Train a toolbox-free logistic presence classifier
%   MODEL = ntTrainPresenceModel(DATAA, LABELA, DATAB, LABELB) trains a
%   binary logistic-regression presence classifier on two CSI datasets.
%   DATAA and DATAB are subcarriers-by-packets-by-captures arrays
%   (e.g. 52-by-8-by-N, complex or magnitude); LABELA and LABELB are the
%   class labels (categorical/string, either scalar or one entry per
%   capture with a single unique value per dataset).
%
%   Each capture is reduced to a feature row by ntCSIFeatures, the
%   feature matrix is z-scored (mu/sigma stored in the model), and the
%   weights are fit by plain batch gradient descent with L2
%   regularization and an adaptive (monotone, backtracking) step size.
%   A stratified 80/20 train/holdout split is done internally and both
%   accuracies are printed and stored.
%
%   MODEL = ntTrainPresenceModel(..., OPTS) accepts a struct OPTS with
%   any of the fields (defaults shown):
%     Lambda          L2 regularization strength        (1e-3)
%     NumIterations   gradient-descent iterations       (2000)
%     HoldoutFraction stratified holdout fraction       (0.2)
%     Seed            RNG seed for the split            (0)
%     Verbose         print progress                    (true)
%
%   MODEL is a struct with fields:
%     w, b            logistic weights (F-by-1) and bias
%     mu, sigma       feature z-score parameters (1-by-F)
%     classNames      2-by-1 categorical [classA; classB]; the sigmoid
%                     output is P(classNames(2))
%     featureNames    1-by-F string array
%     trainAccuracy, holdoutAccuracy   fractions in [0, 1]
%     lambda, numIterations, threshold (0.5)
%
%   Use ntPredictPresence(MODEL, CSI) for inference.
%
%   Self-contained base-MATLAB implementation for toolbox-free use:
%   requires only core MATLAB (no Statistics/Deep Learning or other
%   toolboxes). Replaces the Deep Learning Toolbox CNN of the WLAN
%   sensing example for users without that toolbox.

%   Toolbox-free helper for the RFNM WLAN sensing pipeline.
%   Original clean-room implementation; contains no third-party
%   toolbox-vendor code.

arguments
    dataA {mustBeNumeric}
    labelA
    dataB {mustBeNumeric}
    labelB
    opts (1,1) struct = struct()
end

% ---- Options -----------------------------------------------------------
def = struct('Lambda', 1e-3, 'NumIterations', 2000, ...
    'HoldoutFraction', 0.2, 'Seed', 0, 'Verbose', true);
fn = fieldnames(opts);
for k = 1:numel(fn)
    if ~isfield(def, fn{k})
        error("ntTrainPresenceModel:badOption", ...
            "Unknown option '%s'.", fn{k});
    end
    def.(fn{k}) = opts.(fn{k});
end
lambda = def.Lambda;
nIter = def.NumIterations;
hFrac = def.HoldoutFraction;
verbose = def.Verbose;
if hFrac < 0 || hFrac >= 1
    error("ntTrainPresenceModel:badHoldout", ...
        "HoldoutFraction must be in [0, 1), got %g.", hFrac);
end

% ---- Class names -------------------------------------------------------
nameA = localClassName(labelA, size(dataA, 3), 'labelA');
nameB = localClassName(labelB, size(dataB, 3), 'labelB');
if nameA == nameB
    error("ntTrainPresenceModel:sameClass", ...
        "The two datasets carry the same label '%s'.", nameA);
end
classNames = categorical([nameA; nameB], [nameA; nameB]);

% ---- Feature extraction ------------------------------------------------
[XA, featureNames] = localFeatures(dataA);
XB = localFeatures(dataB);
X = [XA; XB];
y = [zeros(size(XA, 1), 1); ones(size(XB, 1), 1)];  % 1 = classNames(2)
nF = size(X, 2);

% ---- Stratified train/holdout split ------------------------------------
rs = RandStream('mt19937ar', 'Seed', def.Seed);
[trainIdx, holdIdx] = localStratifiedSplit(rs, y, hFrac);
Xtr = X(trainIdx, :);  ytr = y(trainIdx);
Xho = X(holdIdx, :);   yho = y(holdIdx);

% ---- z-score from the training split -----------------------------------
mu = mean(Xtr, 1);
sigma = std(Xtr, 0, 1);
sigma(~isfinite(sigma) | sigma < 1e-12) = 1;
Ztr = (Xtr - mu)./sigma;

% ---- Batch gradient descent with L2 and adaptive step ------------------
[w, b] = localTrainLogistic(Ztr, ytr, lambda, nIter);

% ---- Accuracies ---------------------------------------------------------
trainAcc = localAccuracy(Ztr, ytr, w, b);
if isempty(holdIdx)
    holdAcc = NaN;
else
    Zho = (Xho - mu)./sigma;
    holdAcc = localAccuracy(Zho, yho, w, b);
end

if verbose
    fprintf("ntTrainPresenceModel: classes ['%s' '%s'], %d features\n", ...
        nameA, nameB, nF);
    fprintf("  captures: %d train / %d holdout (of %d + %d)\n", ...
        numel(trainIdx), numel(holdIdx), size(XA, 1), size(XB, 1));
    fprintf("  train accuracy:   %.1f%%\n", 100*trainAcc);
    if isnan(holdAcc)
        fprintf("  holdout accuracy: n/a (no holdout samples)\n");
    else
        fprintf("  holdout accuracy: %.1f%%\n", 100*holdAcc);
    end
end

model = struct('w', w, 'b', b, 'mu', mu, 'sigma', sigma, ...
    'classNames', classNames, 'featureNames', featureNames, ...
    'trainAccuracy', trainAcc, 'holdoutAccuracy', holdAcc, ...
    'lambda', lambda, 'numIterations', nIter, 'threshold', 0.5);

end

% --------------------------------------------------------------------------
function name = localClassName(lbl, nCaptures, argName)
%localClassName Single class name (string) from a scalar or per-capture label
if iscategorical(lbl)
    u = unique(string(lbl(:)));
elseif isstring(lbl) || ischar(lbl) || iscellstr(lbl)
    u = unique(string(lbl));
    u = u(:);
else
    error("ntTrainPresenceModel:badLabelType", ...
        "%s must be categorical, string, char, or cellstr.", argName);
end
u(ismissing(u)) = [];
if numel(u) ~= 1
    error("ntTrainPresenceModel:badLabel", ...
        "%s must contain exactly one unique label, found %d.", ...
        argName, numel(u));
end
nl = numel(lbl(:));
if nl ~= 1 && ~ischar(lbl) && nl ~= nCaptures
    error("ntTrainPresenceModel:labelCountMismatch", ...
        "%s has %d entries but the data has %d captures.", ...
        argName, nl, nCaptures);
end
name = u;
end

% --------------------------------------------------------------------------
function [X, names] = localFeatures(data)
%localFeatures Feature matrix (captures-by-features) from a 52xPxN stack
if ndims(data) > 3 || size(data, 3) < 1
    error("ntTrainPresenceModel:badData", ...
        "Data must be subcarriers-by-packets-by-captures.");
end
n = size(data, 3);
[f1, names] = ntCSIFeatures(abs(double(data(:, :, 1))));
X = zeros(n, numel(f1));
X(1, :) = f1;
for k = 2:n
    X(k, :) = ntCSIFeatures(abs(double(data(:, :, k))));
end
end

% --------------------------------------------------------------------------
function [trainIdx, holdIdx] = localStratifiedSplit(rs, y, hFrac)
%localStratifiedSplit Per-class random split keeping >=1 train sample/class
trainIdx = [];
holdIdx = [];
for c = [0 1]
    idx = find(y == c);
    n = numel(idx);
    perm = idx(randperm(rs, n));
    nHold = min(round(hFrac*n), n - 1);   % keep at least one for training
    holdIdx = [holdIdx; perm(1:nHold)]; %#ok<AGROW>
    trainIdx = [trainIdx; perm(nHold+1:end)]; %#ok<AGROW>
end
trainIdx = sort(trainIdx);
holdIdx = sort(holdIdx);
end

% --------------------------------------------------------------------------
function [w, b] = localTrainLogistic(Z, y, lambda, nIter)
%localTrainLogistic Batch gradient descent, L2 on w, backtracking step
n = size(Z, 1);
w = zeros(size(Z, 2), 1);
b = 0;
eta = 0.5;
L = localLoss(Z, y, w, b, lambda);
for it = 1:nIter
    p = localSigmoid(Z*w + b);
    gw = Z.'*(p - y)/n + lambda*w;
    gb = mean(p - y);
    gNorm = sqrt(sum(gw.^2) + gb^2);
    if gNorm < 1e-9
        break                              % converged
    end
    % Backtracking: shrink the step until the loss does not increase,
    % then gently grow it again (adaptive step size).
    for tries = 1:60
        wNew = w - eta*gw;
        bNew = b - eta*gb;
        LNew = localLoss(Z, y, wNew, bNew, lambda);
        if LNew <= L
            break
        end
        eta = eta/2;
    end
    if LNew > L
        break                              % step underflow: stop
    end
    w = wNew;
    b = bNew;
    converged = (L - LNew < 1e-12);
    L = LNew;
    if converged
        break
    end
    eta = min(eta*1.05, 1e3);
end
end

% --------------------------------------------------------------------------
function L = localLoss(Z, y, w, b, lambda)
%localLoss Mean cross-entropy plus L2 penalty on w
p = localSigmoid(Z*w + b);
p = min(max(p, 1e-12), 1 - 1e-12);
L = -mean(y.*log(p) + (1 - y).*log(1 - p)) + lambda/2*sum(w.^2);
end

% --------------------------------------------------------------------------
function acc = localAccuracy(Z, y, w, b)
%localAccuracy Fraction of correct 0.5-threshold decisions
pred = localSigmoid(Z*w + b) >= 0.5;
acc = mean(pred == (y == 1));
end

% --------------------------------------------------------------------------
function s = localSigmoid(t)
%localSigmoid Numerically safe logistic function
s = 1./(1 + exp(-t));
end
