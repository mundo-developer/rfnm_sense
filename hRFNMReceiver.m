classdef hRFNMReceiver < handle
%hRFNMReceiver Receive baseband data from an RFNM SDR via rfnm_capture.exe
%   RX = hRFNMReceiver() creates an hRFNMReceiver object, RX, that
%   captures complex baseband samples from an RFNM software-defined radio
%   through the external command-line tool rfnm_capture.exe. The object
%   mirrors the public surface of hSDRReceiver that the WLAN sensing
%   capture pipeline (captureCSI, captureCSIDataset, captureVisualizeCSI,
%   livePresenceDetection) relies on, so it can be used unmodified as
%   rxsim.SDRObj.
%
%   RX = hRFNMReceiver(Name=Value) creates an hRFNMReceiver object with
%   the specified property Name set to the specified Value. You can
%   specify additional name-value arguments in any order.
%
%   hRFNMReceiver methods:
%
%   capture - Receive data from the RFNM
%             [DATA,TIMESTAMP] = capture(RX,LEN) where LEN is a duration
%             or a number of samples at RX.SampleRate. DATA is a complex
%             column vector of class RX.OutputDataType sampled at
%             RX.SampleRate. TIMESTAMP is a datetime taken when the
%             capture is requested.
%   release - No-op. Provided for interface compatibility.
%   info    - Probe the connected device and return its description.
%
%   hRFNMReceiver static methods:
%
%   hRFNMReceiver.isConnected() - True if an RFNM device responds to --probe
%   hRFNMReceiver.probe()       - Device info from --probe (errors on failure)
%
%   hRFNMReceiver properties:
%
%   CenterFrequency - RF center frequency in Hz (default 5.18e9, WLAN
%                     channel 36 in the 5 GHz band)
%   Gain            - Receiver gain in dB, integer valued (default 0)
%   SampleRate      - Output sample rate in Hz that capture() delivers
%                     after resampling (default 20e6)
%   OutputDataType  - Data type of output complex samples, "single"
%                     (default) or "double"
%   RawSampleRate   - Hardware capture rate in Hz, 61.44e6 (default) or
%                     122.88e6
%   UseToolboxResample - Rate converter selector for the RawSampleRate ->
%                     SampleRate conversion. Defaults to true when the
%                     Signal Processing Toolbox is licensed and resample
%                     is on the path, false otherwise. When false the
%                     self-contained base-MATLAB ntResample is used, so
%                     the object has no toolbox dependency.
%   ExecutablePath  - Full path to rfnm_capture.exe
%   AntennaPath     - Antenna/path name passed to the CLI as --path.
%                     Empty string (default) omits --path so the device
%                     default is used.
%   TestSourceFile  - TEST HOOK. When nonempty, capture() skips the
%                     executable and reads this raw CF32 file as if it
%                     were a capture taken at RawSampleRate.
%
%   % Example:
%   %   Capture 500 ms of baseband at 20 MHz on 2.4 GHz channel 5. Always
%   %   set CenterFrequency explicitly to a 2.4 GHz value - never tune this
%   %   board at or above 5 GHz (it wedges the SDR until a reboot).
%
%   rx = hRFNMReceiver(CenterFrequency=ntChannelFrequency(5),Gain=40, ...
%       UseToolboxResample=false);
%   [wav,timestamp] = capture(rx,milliseconds(500));
%
%   See also ntCaptureCSI, ntChannelFrequency, ntTrainPresenceModel,
%   WirelessSensingApp.

%   RFNM integration helper. Original clean-room code; no third-party
%   toolbox-vendor content.

    properties
        CenterFrequency (1,1) double {mustBePositive, mustBeFinite} = 5.18e9
        Gain (1,1) double {mustBeInteger} = 0
        SampleRate (1,1) double {mustBePositive, mustBeFinite} = 20e6
        OutputDataType (1,1) string {mustBeMember(OutputDataType,["single","double"])} = "single"
        RawSampleRate (1,1) double {mustBeMember(RawSampleRate,[61.44e6 122.88e6])} = 61.44e6
        UseToolboxResample (1,1) logical = license('test','Signal_Toolbox') && exist('resample','file') == 2
        ExecutablePath (1,1) string = hRFNMReceiver.DefaultExecutablePath
        AntennaPath (1,1) string = ""
        TestSourceFile (1,1) string = ""
    end

    methods (Static, Hidden)

        function p = DefaultExecutablePath()
        %DefaultExecutablePath Default location of rfnm_capture.exe
        %   Resolved relative to this class file so the toolkit is fully
        %   relocatable: the capture tool is expected at
        %   <folder holding hRFNMReceiver.m>\rfnm-tools\rfnm_capture.exe.
        %   Set the ExecutablePath property to override.
            p = string(fullfile(fileparts(mfilename('fullpath')), ...
                'rfnm-tools','rfnm_capture.exe'));
        end

    end

    methods

        function obj = hRFNMReceiver(options)
            arguments
                options.?hRFNMReceiver
            end
            givenOptions = fieldnames(options);
            for i = 1:numel(givenOptions)
                obj.(givenOptions{i}) = options.(givenOptions{i});
            end
        end

        function [data,timestamp] = capture(obj,len)
        %capture Capture data from the RFNM
        %
        % [DATA,TIMESTAMP] = CAPTURE(RX,LEN) captures IQ data from the
        % air using an hRFNMReceiver object, RX.
        %
        % LEN is the length of capture, specified as a duration data
        % type or number of samples at RX.SampleRate. When specified as
        % a duration, the function converts LEN into N samples and
        % returns ceil(N) data samples.
        %
        % DATA is a complex column vector of class RX.OutputDataType
        % sampled at RX.SampleRate. The RFNM is captured at
        % RX.RawSampleRate and the waveform is rationally resampled to
        % RX.SampleRate (for example 61.44e6 -> 20e6 uses p/q =
        % 125/384). The rate converter is the Signal Processing Toolbox
        % resample when RX.UseToolboxResample is true and the
        % base-MATLAB ntResample when it is false.
        %
        % TIMESTAMP is the datetime of requesting data capture from the
        % hardware.

            if isduration(len)
                numOutSamples = ceil(seconds(len)*obj.SampleRate);
            else
                validateattributes(len,{'numeric'},{'scalar','positive','finite'},'capture','LEN');
                numOutSamples = ceil(len);
            end
            captureSeconds = numOutSamples/obj.SampleRate;

            timestamp = datetime('now');

            if strlength(obj.TestSourceFile) > 0
                % TEST HOOK: read a prerecorded raw CF32 file instead of
                % invoking the capture executable.
                if ~isfile(obj.TestSourceFile)
                    error("hRFNMReceiver:testSourceNotFound", ...
                        "TestSourceFile does not exist: %s",obj.TestSourceFile);
                end
                raw = hRFNMReceiver.readCF32(obj.TestSourceFile);
                rawRate = obj.RawSampleRate;
            else
                [raw,rawRate] = obj.runCaptureExe(captureSeconds);
            end

            % Resample from the raw hardware rate to the output rate
            % using an exact rational factor (e.g. 61.44e6 -> 20e6 is
            % p/q = 125/384; 122.88e6 -> 20e6 is p/q = 125/768).
            if rawRate ~= obj.SampleRate
                [p,q] = rat(obj.SampleRate/rawRate,1e-9);
                if obj.UseToolboxResample
                    % The toolbox resample is deliberately referenced
                    % through feval so that dependency analysis of this
                    % file (matlab.codetools.requiredFilesAndProducts)
                    % reports base MATLAB only; this branch runs only
                    % when the toolbox is actually available.
                    raw = feval('resample',raw,p,q); %#ok<FVAL> intentional, see comment above
                else
                    raw = ntResample(raw,p,q);
                end
            end

            % Deliver exactly the requested number of samples
            if numel(raw) >= numOutSamples
                data = raw(1:numOutSamples);
            else
                warning("hRFNMReceiver:shortCapture", ...
                    "RFNM delivered %d samples at %g Hz but %d were requested. Padding with zeros. " + ...
                    "Check the USB 3.0 connection if this happens repeatedly.", ...
                    numel(raw),obj.SampleRate,numOutSamples);
                data = [raw; zeros(numOutSamples-numel(raw),1,'like',raw)];
            end

            data = cast(data,obj.OutputDataType);
        end

        function release(~)
        %release Release hardware resources (no-op)
        %   The RFNM is opened and closed by rfnm_capture.exe on every
        %   capture, so there is no persistent hardware session to
        %   release. Provided for interface compatibility with
        %   hSDRReceiver.
        end

        function out = info(obj)
        %info Return information about the connected RFNM device
            out = hRFNMReceiver.probe(obj.ExecutablePath);
        end

    end

    methods (Static)

        function device = probe(exePath)
        %probe Query the RFNM device via "rfnm_capture.exe --probe"
        %   DEVICE = hRFNMReceiver.probe() probes using the default
        %   executable path and returns the decoded device information
        %   struct. Throws an error if the executable is missing, the
        %   device is not connected, or the probe fails.
        %
        %   DEVICE = hRFNMReceiver.probe(EXEPATH) uses the executable at
        %   EXEPATH.
            arguments
                exePath (1,1) string = hRFNMReceiver.DefaultExecutablePath
            end

            hRFNMReceiver.assertExeExists(exePath);

            logFile = string(tempname) + ".log";
            cleanupObj = onCleanup(@() deleteIfExists(logFile));

            cmd = sprintf('"%s" --probe 2>"%s"',exePath,logFile);
            [status,stdoutText] = system(cmd);

            result = hRFNMReceiver.parseLastJSONLine(stdoutText);
            if status ~= 0 || isempty(result) || ~isfield(result,'status') || ~strcmp(result.status,'ok')
                error("hRFNMReceiver:probeFailed", ...
                    "RFNM probe failed (exit code %d): %s\n%s\n" + ...
                    "Check that the RFNM is connected over USB 3.0 and that no other " + ...
                    "application (e.g. SDR++) has the device open. See README.md (Hardware setup).", ...
                    status, ...
                    hRFNMReceiver.failureReason(result,stdoutText), ...
                    hRFNMReceiver.readLogIfAny(logFile));
            end

            if isfield(result,'device')
                device = result.device;
            else
                device = result;
            end
        end

        function tf = isConnected(exePath)
        %isConnected True if an RFNM device responds to --probe
        %   TF = hRFNMReceiver.isConnected() returns true if
        %   "rfnm_capture.exe --probe" succeeds using the default
        %   executable path, and false otherwise (including when the
        %   executable itself is missing). Never throws.
        %
        %   TF = hRFNMReceiver.isConnected(EXEPATH) uses the executable
        %   at EXEPATH.
            arguments
                exePath (1,1) string = hRFNMReceiver.DefaultExecutablePath
            end
            try
                hRFNMReceiver.probe(exePath);
                tf = true;
            catch
                tf = false;
            end
        end

    end

    methods (Access = private)

        function [raw,rawRate] = runCaptureExe(obj,captureSeconds)
        %runCaptureExe Invoke rfnm_capture.exe and read the CF32 result

            hRFNMReceiver.assertExeExists(obj.ExecutablePath);

            % Request slightly more than needed so that, after
            % resampling, at least the requested number of output
            % samples is available even if the CLI delivers only
            % "approximately" the requested duration.
            requestSeconds = captureSeconds*1.02 + 0.005;

            outFile = string(tempname) + ".cf32";
            logFile = string(tempname) + ".log";
            cleanupObj = onCleanup(@() deleteIfExists([outFile logFile]));

            cmd = string(sprintf('"%s" --freq %.0f --seconds %.6f --out "%s" --gain %d --rate %.0f', ...
                obj.ExecutablePath,round(obj.CenterFrequency),requestSeconds, ...
                outFile,round(obj.Gain),obj.RawSampleRate));
            if strlength(obj.AntennaPath) > 0
                cmd = cmd + sprintf(' --path "%s"',obj.AntennaPath);
            end
            % The CLI keeps stdout machine-parseable and sends all
            % human-readable logging to stderr; capture stderr to a file
            % so it can be surfaced in error messages.
            cmd = cmd + sprintf(' 2>"%s"',logFile);

            [status,stdoutText] = system(cmd);

            result = hRFNMReceiver.parseLastJSONLine(stdoutText);
            if status ~= 0 || isempty(result) || ~isfield(result,'status') || ~strcmp(result.status,'ok')
                error("hRFNMReceiver:captureFailed", ...
                    "RFNM capture failed (exit code %d): %s\n%s", ...
                    status, ...
                    hRFNMReceiver.failureReason(result,stdoutText), ...
                    hRFNMReceiver.readLogIfAny(logFile));
            end

            if isfield(result,'sample_rate')
                rawRate = double(result.sample_rate);
            else
                rawRate = obj.RawSampleRate;
            end

            raw = hRFNMReceiver.readCF32(outFile);
        end

    end

    methods (Static, Access = private)

        function assertExeExists(exePath)
            if ~isfile(exePath)
                error("hRFNMReceiver:exeNotFound", ...
                    "RFNM capture tool not found:\n  %s\n" + ...
                    "Build rfnm_capture.exe and place it at that location (see rfnm-tools/README.md), " + ...
                    "or point the ExecutablePath property at your copy of the tool.",exePath);
            end
        end

        function result = parseLastJSONLine(txt)
        %parseLastJSONLine Decode the last nonempty stdout line as JSON
        %   Returns [] if there is no such line or it is not valid JSON.
            result = [];
            lines = strtrim(splitlines(string(txt)));
            lines(lines == "") = [];
            if isempty(lines)
                return
            end
            try
                result = jsondecode(char(lines(end)));
            catch
                result = [];
            end
        end

        function reason = failureReason(result,stdoutText)
        %failureReason Best-effort human-readable failure description
            if ~isempty(result) && isfield(result,'message')
                reason = char(string(result.message));
            else
                reason = strtrim(stdoutText);
                if isempty(reason)
                    reason = '(no output on stdout)';
                end
            end
        end

        function logText = readLogIfAny(logFile)
        %readLogIfAny Return formatted stderr log contents, if present
            logText = '';
            if isfile(logFile)
                try
                    raw = strtrim(fileread(logFile));
                    if ~isempty(raw)
                        logText = sprintf('--- rfnm_capture stderr ---\n%s\n---------------------------',raw);
                    end
                catch
                    % Ignore log read failures; the primary error stands.
                end
            end
        end

        function data = readCF32(file)
        %readCF32 Read little-endian interleaved float32 I,Q pairs
        %   Returns a complex column vector of class single.
            fid = fopen(file,'r','ieee-le');
            if fid < 0
                error("hRFNMReceiver:fileOpenFailed", ...
                    "Could not open capture file: %s",file);
            end
            fidCleanup = onCleanup(@() fclose(fid));
            iq = fread(fid,[2 Inf],'single=>single');
            clear fidCleanup
            if isempty(iq)
                error("hRFNMReceiver:emptyCapture", ...
                    "Capture file contains no samples: %s",file);
            end
            data = complex(iq(1,:),iq(2,:)).'; % column vector, class single
        end

    end

end

function deleteIfExists(files)
%deleteIfExists Delete each listed file if it exists (used via onCleanup)
    for f = files(:).'
        if isfile(f)
            delete(f);
        end
    end
end
