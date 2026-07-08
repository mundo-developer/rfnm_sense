function [label, prob] = ntPredictPresence(model, csi)
%ntPredictPresence Classify presence from one (or more) CSI captures
%   [LABEL, PROB] = ntPredictPresence(MODEL, CSI) classifies the CSI
%   capture CSI (subcarriers-by-packets, e.g. 52-by-8, complex or
%   magnitude) with a model trained by ntTrainPresenceModel. Features
%   are extracted with ntCSIFeatures, z-scored with the model's
%   mu/sigma, and passed through the logistic (sigmoid) decision:
%   the sigmoid output is P(MODEL.classNames(2)).
%
%   LABEL is the predicted class as a categorical scalar (categories =
%   MODEL.classNames) and PROB is the probability of that predicted
%   label (in [0.5, 1] unless the threshold was changed).
%
%   CSI may also be a subcarriers-by-packets-by-N stack, in which case
%   LABEL is an N-by-1 categorical vector and PROB an N-by-1 double.
%
%   Self-contained base-MATLAB implementation for toolbox-free use:
%   requires only core MATLAB (no Statistics/Deep Learning or other
%   toolboxes).

%   Toolbox-free helper for the RFNM WLAN sensing pipeline.
%   Original clean-room implementation; contains no third-party
%   toolbox-vendor code.

arguments
    model (1,1) struct
    csi {mustBeNumeric}
end

if ndims(csi) > 3
    error("ntPredictPresence:badInput", ...
        "CSI must be subcarriers-by-packets(-by-captures).");
end
n = size(csi, 3);
thr = 0.5;
if isfield(model, 'threshold')
    thr = model.threshold;
end

names = strings(n, 1);
prob = zeros(n, 1);
classStr = string(model.classNames(:));
for k = 1:n
    feat = ntCSIFeatures(abs(double(csi(:, :, k))));
    z = (feat - model.mu)./model.sigma;
    t = sum(z(:).*model.w(:)) + model.b;
    p2 = 1/(1 + exp(-t));                        % P(classNames(2))
    pick2 = double(p2 >= thr);                   % 1 if classNames(2)
    names(k) = classStr(1 + pick2);
    prob(k) = pick2*p2 + (1 - pick2)*(1 - p2);
end

label = categorical(names, classStr);

end
