classdef WirelessSensingApp < handle
%WirelessSensingApp Control-panel GUI for RFNM-based WLAN sensing captures.
%
%   APP = WirelessSensingApp launches a single-window programmatic app
%   (uifigure + uigridlayout, no .mlapp) that drives the RFNM SDR through
%   the WLAN sensing capture pipeline in this folder:
%
%     * Board Connection  - ping the management IP, probe the radio over
%                           USB, or reboot the board over SSH.
%     * Radio Config      - channel / gain / capture duration / packets
%                           per capture; builds the hRFNMReceiver object.
%     * Wi-Fi Scan        - sweep channels 1-13 counting extracted OFDM
%                           packets to find the busiest channel.
%     * Capture           - single diagnostic capture (IQ spectrum + CSI
%                           magnitude + CSI periodogram) or a checkpointed
%                           labeled CSI dataset run for CNN training.
%
%   USB vs IP: IQ data flows over the USB 3.0 link ONLY (rfnm_capture.exe
%   via hRFNMReceiver). The board IP address is a management interface for
%   ping and SSH reboot; it cannot stream samples. A reachable IP does NOT
%   mean captures will work, and vice versa.
%
%   5 GHz WEDGE HAZARD: tuning the fitted Lime daughterboard to >= ~3.5 GHz
%   does not merely fail - it wedges the board's SDR state machine and every
%   subsequent capture fails until the board reboots. hRFNMReceiver's
%   built-in default CenterFrequency is 5.18 GHz, so the object must never
%   be constructed without an explicit CenterFrequency. This app is
%   structurally safe: the only tunable choices it offers are 2.4 GHz
%   channels 1-13, and every hRFNMReceiver construction and retune goes
%   through wlanChannelFrequency(ch,2.4) or ntChannelFrequency(ch) - both
%   2.4 GHz-only by construction. If the board does get wedged by
%   other code, use [Reboot Board] and wait ~60-80 s.
%
%   The app constructs fine with no radio and no network attached; every
%   hardware operation is guarded and logs a message instead of throwing.
%
%   TOOLBOX-FREE MODE: the app runs with or without the WLAN Toolbox and
%   the Signal Processing Toolbox. At startup it detects both
%   (HasWLANToolbox / HasSPT properties) and sets the 'Toolbox-free mode'
%   checkbox in the Radio Configuration panel accordingly; when a required
%   toolbox is missing the checkbox is forced on and disabled. With the
%   box checked, every processing step routes to the self-contained
%   base-MATLAB nt* implementations in this folder (ntChannelFrequency,
%   ntCaptureCSI, ntPSD, ntPeriodogram, and ntResample inside
%   hRFNMReceiver); unchecked, the original toolbox pipeline is used
%   (wlanChannelFrequency, captureCSIRFNM, pwelch, csi2periodogram,
%   resample). Both modes produce the same 52-by-P CSI convention and the
%   same dataset checkpoint format. Toolbox functions are reached only
%   through feval inside the toolbox branch, so dependency analysis of
%   this file (matlab.codetools.requiredFilesAndProducts) reports base
%   MATLAB only.
%
%   All operations are public methods with stable names so tests can drive
%   the app programmatically (the UI buttons bind to the same methods):
%
%     onPing, onProbe, onReboot, onApplyConfig, onScan, onStopScan,
%     onUseBest, onSingleCapture, onStartDataset, onStopDataset,
%     onToolboxModeChanged, toolboxFreeMode
%
%   % Example:
%   app = WirelessSensingApp;
%   app.onProbe();          % same as clicking [Probe USB]
%   app.onApplyConfig();    % build app.RX from the panel settings
%
%   Dataset runs checkpoint to fullfile(pwd,"dataset-<label>-app.mat")
%   holding data (52-by-P-by-N complex single), labels (N-by-1
%   categorical) and timestamps (N-by-1 datetime); rerunning with the same
%   label resumes from the file.
%
%   See also hRFNMReceiver, captureCSIRFNM, csi2periodogram, ntCaptureCSI,
%   ntChannelFrequency, ntPSD, ntPeriodogram, ntTrainPresenceModel.

%   RFNM integration helper. Original clean-room code; no third-party
%   toolbox-vendor content.

    properties
        RX = []                                 % hRFNMReceiver, empty until Apply Config
        StopRequested (1,1) logical = false     % set by Stop buttons and figure close
        ScanCounts (1,13) double = zeros(1,13)  % OFDM packets per channel from last scan
        DeviceInfo = []                         % device struct from last successful probe
        Busy (1,1) logical = false              % true while a radio operation is running
        UI struct = struct()                    % all graphics handles
    end

    properties (SetAccess = immutable)
        HasWLANToolbox (1,1) logical = false    % WLAN Toolbox licensed and on the path
        HasSPT (1,1) logical = false            % Signal Processing Toolbox licensed and on the path
    end

    methods

        function app = WirelessSensingApp()
            % Detect the optional toolboxes once; the 'Toolbox-free mode'
            % checkbox defaults from this and is forced on (and disabled)
            % when the toolbox pipeline cannot run.
            %
            % This release does not ship the toolbox capture pipeline
            % (captureCSIRFNM and its dependencies), so the toolbox branch
            % is required to be absent: HasWLANToolbox additionally checks
            % that captureCSIRFNM is on the path. On a toolbox-licensed
            % machine without those files this stays false, forcing the
            % self-contained nt* pipeline on and disabling the checkbox.
            app.HasWLANToolbox = license('test','WLAN_System_Toolbox') && ...
                exist('wlanChannelFrequency','file') > 0 && ...
                exist('captureCSIRFNM','file') > 0;
            app.HasSPT = license('test','Signal_Toolbox') && ...
                exist('pwelch','file') > 0 && exist('resample','file') > 0;
            buildUI(app);
            logMsg(app,'App started. [Probe USB] to verify the radio, then [Apply Config].');
            logMsg(app,sprintf('Toolboxes detected: WLAN=%d, Signal Processing=%d.', ...
                app.HasWLANToolbox,app.HasSPT));
            logModeStatus(app);
        end

        function delete(app)
            app.StopRequested = true;
            if isfield(app.UI,'Figure') && ~isempty(app.UI.Figure) && isvalid(app.UI.Figure)
                delete(app.UI.Figure);
            end
        end

        % ------------------------- Board Connection -------------------------

        function onPing(app)
        %onPing Ping the board's management IP (not the IQ data path)
            try
                ip = strtrim(app.UI.IPField.Value);
                logMsg(app,sprintf('Pinging %s (management interface only - IQ flows over USB)...',ip));
                [status,out] = system(sprintf('ping -n 1 -w 1000 %s',ip));
                if status == 0 && contains(out,'TTL=')
                    logMsg(app,sprintf('%s is reachable.',ip));
                else
                    logMsg(app,sprintf(['%s did not answer. SSH reboot will not work, ' ...
                        'but USB capture may still be fine.'],ip));
                end
            catch err
                logMsg(app,sprintf('Ping failed: %s',err.message));
            end
        end

        function onProbe(app)
        %onProbe Probe the RFNM over USB and show the device details
            if ~beginOp(app)
                return
            end
            setBusy(app,true);
            cleaner = onCleanup(@() endBusy(app));
            try
                logMsg(app,'Probing the RFNM over USB...');
                device = hRFNMReceiver.probe();
                app.DeviceInfo = device;
                app.UI.Lamp.Color = [0.13 0.72 0.30];
                info = WirelessSensingApp.formatDeviceInfo(device);
                app.UI.DeviceLabel.Text = info;
                logMsg(app,['Probe OK. ' info]);
            catch err
                app.DeviceInfo = [];
                if isvalid(app)
                    app.UI.Lamp.Color = [0.85 0.16 0.16];
                    app.UI.DeviceLabel.Text = 'No device detected';
                    logMsg(app,sprintf('Probe failed: %s',err.message));
                end
            end
        end

        function onReboot(app)
        %onReboot Reboot the board over SSH (recovers a wedged SDR state machine)
            try
                ip = strtrim(app.UI.IPField.Value);
                % Detached reboot so the SSH session dropping does not kill it.
                cmd = sprintf(['ssh -o ConnectTimeout=5 -o NumberOfPasswordPrompts=0 root@%s ' ...
                    '"nohup sh -c ''sleep 1; /sbin/reboot'' >/dev/null 2>&1 &"'],ip);
                logMsg(app,sprintf('Sending reboot to root@%s over SSH...',ip));
                [status,out] = system(cmd);
                if status == 0
                    app.UI.Lamp.Color = [0.85 0.16 0.16];
                    app.UI.DeviceLabel.Text = 'Rebooting...';
                    app.DeviceInfo = [];
                    logMsg(app,'Rebooting - radio back in ~60-80 s (first capture after boot is slow).');
                else
                    logMsg(app,sprintf('Reboot command failed (exit %d): %s',status,strtrim(out)));
                end
            catch err
                logMsg(app,sprintf('Reboot failed: %s',err.message));
            end
        end

        % ------------------------ Radio Configuration -----------------------

        function onApplyConfig(app)
        %onApplyConfig Build app.RX from the panel settings (2.4 GHz only)
            try
                ch = app.UI.ChannelDropDown.Value;
                gain = round(app.UI.GainSpinner.Value);
                % 2.4 GHz band by construction - never tune this board >= 3.5 GHz
                % (see the 5 GHz wedge hazard note in the class help).
                freq = channelFrequency(app,ch);
                % Toolbox-free mode also switches the receiver's internal
                % rate converter to the base-MATLAB ntResample.
                useTbxResample = ~toolboxFreeMode(app) && app.HasSPT;
                app.RX = hRFNMReceiver(Gain=gain,CenterFrequency=freq, ...
                    UseToolboxResample=useTbxResample);
                logMsg(app,sprintf(['Radio configured: channel %d (%.0f MHz), gain %d dB, ' ...
                    '%d ms captures, %d packets/capture (%s pipeline).'], ...
                    ch,freq/1e6,gain,app.UI.DurationSpinner.Value, ...
                    app.UI.PacketsSpinner.Value,pipelineName(app)));
            catch err
                logMsg(app,sprintf('Apply Config failed: %s',err.message));
            end
        end

        function onToolboxModeChanged(app)
        %onToolboxModeChanged Apply the 'Toolbox-free mode' checkbox state
        %   The CSI / PSD / periodogram / channel-frequency routing reads
        %   the checkbox at call time; only the already-built receiver's
        %   rate converter needs to be retargeted here.
            if ~isempty(app.RX)
                app.RX.UseToolboxResample = ~toolboxFreeMode(app) && app.HasSPT;
            end
            logModeStatus(app);
        end

        function tf = toolboxFreeMode(app)
        %toolboxFreeMode True when the base-MATLAB nt* pipeline is selected
            if isfield(app.UI,'ToolboxFreeCheck') && isvalid(app.UI.ToolboxFreeCheck)
                tf = logical(app.UI.ToolboxFreeCheck.Value);
            else
                % UI not built (or torn down): fall back to the detection default
                tf = ~(app.HasWLANToolbox && app.HasSPT);
            end
        end

        % ----------------------------- Wi-Fi Scan ----------------------------

        function onScan(app)
        %onScan Sweep channels 1-13 counting extracted OFDM packets
            if ~beginOp(app) || ~radioReady(app)
                return
            end
            app.StopRequested = false;
            setBusy(app,true);
            cleaner = onCleanup(@() endBusy(app));
            try
                logMsg(app,'Scanning channels 1-13 (300 ms, up to 4 OFDM packets each)...');
                counts = zeros(1,13);
                app.ScanCounts = counts;
                stopped = false;
                for ch = 1:13
                    if ~isvalid(app) || app.StopRequested
                        stopped = true;
                        break
                    end
                    app.RX.CenterFrequency = channelFrequency(app,ch); % 2.4 GHz only
                    try
                        csi = captureSegmentedCSI(app,milliseconds(300),4);
                        counts(ch) = size(csi,2);
                    catch err
                        counts(ch) = 0;
                        logMsg(app,sprintf('Channel %d: %s',ch,err.message));
                    end
                    app.ScanCounts = counts;
                    bar(app.UI.AxScan,1:13,counts);
                    drawnow limitrate
                end
                if isvalid(app)
                    if stopped
                        logMsg(app,'Scan stopped.');
                    end
                    [bestCount,bestCh] = max(counts);
                    if bestCount > 0
                        app.UI.BestLabel.Text = sprintf('Best channel: %d (%d packets)',bestCh,bestCount);
                        logMsg(app,sprintf('Scan done. Best channel: %d with %d OFDM packets.',bestCh,bestCount));
                    else
                        app.UI.BestLabel.Text = 'Best channel: - (no packets found)';
                        logMsg(app,'Scan done. No OFDM packets found on any channel.');
                    end
                end
            catch err
                if isvalid(app)
                    logMsg(app,sprintf('Scan failed: %s',err.message));
                end
            end
            % Always restore the configured channel. This is a property set
            % only (no RF I/O happens until the next capture), so it cannot
            % fail or wedge anything.
            if isvalid(app) && ~isempty(app.RX)
                app.RX.CenterFrequency = channelFrequency(app,app.UI.ChannelDropDown.Value);
            end
        end

        function onStopScan(app)
        %onStopScan Request the running scan to halt after the current channel
            app.StopRequested = true;
            logMsg(app,'Stop requested - the scan will halt after the current channel.');
        end

        function onUseBest(app)
        %onUseBest Adopt the best scanned channel and apply the configuration
            try
                [bestCount,bestCh] = max(app.ScanCounts);
                if bestCount <= 0
                    logMsg(app,'No scan results yet - run [Scan Band] first.');
                    return
                end
                app.UI.ChannelDropDown.Value = bestCh;
                logMsg(app,sprintf('Channel set to %d from scan results.',bestCh));
                onApplyConfig(app);
            catch err
                logMsg(app,sprintf('Use Best failed: %s',err.message));
            end
        end

        % ------------------------------ Capture ------------------------------

        function onSingleCapture(app)
        %onSingleCapture One capture: IQ spectrum + CSI magnitude + periodogram
            if ~beginOp(app) || ~radioReady(app)
                return
            end
            app.StopRequested = false;
            setBusy(app,true);
            cleaner = onCleanup(@() endBusy(app));
            try
                durationMs = app.UI.DurationSpinner.Value;
                numPackets = app.UI.PacketsSpinner.Value;
                logMsg(app,sprintf('Capturing %d ms of IQ...',durationMs));
                y = capture(app.RX,milliseconds(durationMs));
                plotPSD(app,y);
                logMsg(app,sprintf('IQ captured. Extracting per-segment CSI (%s pipeline)...', ...
                    pipelineName(app)));
                csi = captureSegmentedCSI(app,milliseconds(durationMs),numPackets);
                if isempty(csi)
                    logMsg(app,'No OFDM packets detected - try a busier channel or a longer capture.');
                else
                    plotCSI(app,csi);
                    logMsg(app,sprintf('CSI extracted: %d/%d segments filled.',size(csi,2),numPackets));
                end
            catch err
                if isvalid(app)
                    logMsg(app,sprintf('Single capture failed: %s',err.message));
                end
            end
        end

        function onStartDataset(app)
        %onStartDataset Record a checkpointed, labeled CSI dataset
            if ~beginOp(app) || ~radioReady(app)
                return
            end
            app.StopRequested = false;
            setBusy(app,true);
            cleaner = onCleanup(@() endBusy(app));
            try
                labelText  = strtrim(string(app.UI.LabelDropDown.Value));
                target     = app.UI.TargetSpinner.Value;
                durationMs = app.UI.DurationSpinner.Value;
                numPackets = app.UI.PacketsSpinner.Value;
                ckpt = string(fullfile(pwd, ...
                    "dataset-" + WirelessSensingApp.sanitizeLabel(labelText) + "-app.mat"));

                data = zeros(52,numPackets,0,'single');
                labels = categorical(strings(0,1));
                timestamps = datetime.empty(0,1);
                if isfile(ckpt)
                    S = load(ckpt,'data','labels','timestamps');
                    if size(S.data,1) == 52 && size(S.data,2) == numPackets
                        data = S.data;
                        labels = S.labels;
                        timestamps = S.timestamps;
                        logMsg(app,sprintf('Resuming %s: %d/%d captures already saved.', ...
                            ckpt,size(data,3),target));
                    else
                        logMsg(app,sprintf(['Checkpoint %s holds %d-packet captures but ' ...
                            'Packets/capture is %d. Match the setting or move the file aside.'], ...
                            ckpt,size(S.data,2),numPackets));
                        return
                    end
                end

                logMsg(app,sprintf(['Dataset run "%s": target %d captures of %d ms x %d packets ' ...
                    '(%s pipeline) -> %s'], ...
                    labelText,target,durationMs,numPackets,pipelineName(app),ckpt));
                app.UI.ProgressLabel.Text = sprintf('%d/%d',size(data,3),target);

                shortfalls = 0;  % consecutive captures with < numPackets filled segments
                radioErrors = 0; % consecutive captures that threw
                sinceSave = 0;
                while isvalid(app) && ~app.StopRequested && size(data,3) < target
                    try
                        [csi,ts] = captureSegmentedCSI(app,milliseconds(durationMs),numPackets);
                        radioErrors = 0;
                    catch err
                        radioErrors = radioErrors + 1;
                        logMsg(app,sprintf('Capture error (%d/3 consecutive): %s', ...
                            radioErrors,err.message));
                        if radioErrors >= 3
                            logMsg(app,['Radio errored 3x consecutively - stopping the dataset run. ' ...
                                'Probe the board; if it was tuned >= 5 GHz it needs a reboot.']);
                            break
                        end
                        drawnow limitrate
                        continue
                    end

                    if size(csi,2) < numPackets
                        % Short capture: some time segments held no OFDM packet.
                        % Never abort for this - just keep retrying.
                        shortfalls = shortfalls + 1;
                        logMsg(app,sprintf('Short capture: %d/%d segments filled (%d consecutive) - retrying.', ...
                            size(csi,2),numPackets,shortfalls));
                        if shortfalls >= 3
                            logMsg(app,['3 consecutive short captures - still retrying; consider a ' ...
                                'busier channel, a longer duration, or fewer packets/capture.']);
                            shortfalls = 0;
                        end
                        drawnow limitrate
                        continue
                    end
                    shortfalls = 0;

                    data = cat(3,data,csi);
                    labels = [labels; categorical(labelText)];  %#ok<AGROW>
                    timestamps = [timestamps; ts];              %#ok<AGROW>

                    plotCSI(app,csi);
                    app.UI.ProgressLabel.Text = sprintf('%d/%d',size(data,3),target);

                    sinceSave = sinceSave + 1;
                    if sinceSave >= 10
                        saveCheckpoint(app,ckpt,data,labels,timestamps);
                        sinceSave = 0;
                    end
                    drawnow limitrate
                end

                saveCheckpoint(app,ckpt,data,labels,timestamps);
                if isvalid(app)
                    app.UI.ProgressLabel.Text = sprintf('%d/%d',size(data,3),target);
                    logMsg(app,sprintf('Dataset run ended at %d/%d captures. Checkpoint: %s', ...
                        size(data,3),target,ckpt));
                end
            catch err
                if isvalid(app)
                    logMsg(app,sprintf('Dataset run failed: %s',err.message));
                end
            end
        end

        function onStopDataset(app)
        %onStopDataset Request the dataset run to checkpoint and halt
            app.StopRequested = true;
            logMsg(app,'Stop requested - the dataset run will checkpoint and halt after the current capture.');
        end

        % ------------------------------ Logging ------------------------------

        function logMsg(app,msg)
        %logMsg Append a timestamped single-line entry to the log panel
            if ~isfield(app.UI,'Log') || ~isvalid(app.UI.Log)
                return
            end
            stamp = char(datetime('now','Format','HH:mm:ss'));
            msg = strrep(char(string(msg)),newline,' | ');
            entry = sprintf('[%s] %s',stamp,msg);
            v = app.UI.Log.Value;
            if ~iscell(v)
                v = cellstr(v);
            end
            if isscalar(v) && isempty(v{1})
                v = {};
            end
            v{end+1} = entry;
            if numel(v) > 300
                v = v(end-299:end); % keep the log bounded
            end
            app.UI.Log.Value = v;
            try
                scroll(app.UI.Log,'bottom');
            catch
                % scroll is cosmetic; never let it break an operation
            end
            drawnow limitrate
        end

    end

    methods (Access = private)

        function buildUI(app)
        %buildUI Create the figure, panels, controls and axes

            fig = uifigure(Name='RFNM Wireless Sensing',Position=[80 80 1320 780]);
            fig.CloseRequestFcn = @(~,~) onFigureClose(app);
            app.UI.Figure = fig;

            main = uigridlayout(fig,[1 2]);
            main.ColumnWidth = {340,'1x'};
            main.RowHeight = {'1x'};

            % ---------------- Left column: controls ----------------
            left = uigridlayout(main,[5 1]);
            left.Layout.Row = 1;
            left.Layout.Column = 1;
            left.RowHeight = {'fit','fit','fit','fit','1x'};
            left.Padding = [0 0 0 0];
            left.RowSpacing = 8;

            % Panel 1: Board Connection
            p = uipanel(left,Title='Board Connection');
            p.Layout.Row = 1;
            g = uigridlayout(p,[3 3]);
            g.RowHeight = {'fit','fit','fit'};
            g.ColumnWidth = {'fit','1x','1x'};

            lbl = uilabel(g,Text='Board IP');
            lbl.Layout.Row = 1;
            lbl.Layout.Column = 1;
            app.UI.IPField = uieditfield(g,'text',Value='192.168.1.14', ...
                Tooltip='Management/SSH interface only - IQ data flows over USB 3.0');
            app.UI.IPField.Layout.Row = 1;
            app.UI.IPField.Layout.Column = [2 3];

            app.UI.PingBtn = uibutton(g,Text='Ping',ButtonPushedFcn=@(~,~)onPing(app));
            app.UI.PingBtn.Layout.Row = 2;
            app.UI.PingBtn.Layout.Column = 1;
            app.UI.ProbeBtn = uibutton(g,Text='Probe USB',ButtonPushedFcn=@(~,~)onProbe(app));
            app.UI.ProbeBtn.Layout.Row = 2;
            app.UI.ProbeBtn.Layout.Column = 2;
            app.UI.RebootBtn = uibutton(g,Text='Reboot Board',ButtonPushedFcn=@(~,~)onReboot(app));
            app.UI.RebootBtn.Layout.Row = 2;
            app.UI.RebootBtn.Layout.Column = 3;

            app.UI.Lamp = uilamp(g);
            app.UI.Lamp.Color = [0.65 0.65 0.65];
            app.UI.Lamp.Layout.Row = 3;
            app.UI.Lamp.Layout.Column = 1;
            app.UI.DeviceLabel = uilabel(g,Text='Not probed yet',WordWrap='on');
            app.UI.DeviceLabel.Layout.Row = 3;
            app.UI.DeviceLabel.Layout.Column = [2 3];

            % Panel 2: Radio Configuration
            p = uipanel(left,Title='Radio Configuration');
            p.Layout.Row = 2;
            g = uigridlayout(p,[6 2]);
            g.RowHeight = {'fit','fit','fit','fit','fit','fit'};
            g.ColumnWidth = {'fit','1x'};

            lbl = uilabel(g,Text='Channel');
            lbl.Layout.Row = 1;
            lbl.Layout.Column = 1;
            % ntChannelFrequency matches wlanChannelFrequency(ch,2.4) exactly
            % for channels 1-13 and needs no toolbox, so the dropdown text
            % is built with it in both modes.
            freqsMHz = ntChannelFrequency(1:13)/1e6;
            items = arrayfun(@(ch) sprintf('Ch %d (%d MHz)',ch,freqsMHz(ch)), ...
                1:13,UniformOutput=false);
            app.UI.ChannelDropDown = uidropdown(g,Items=items,ItemsData=1:13,Value=5);
            app.UI.ChannelDropDown.Layout.Row = 1;
            app.UI.ChannelDropDown.Layout.Column = 2;

            lbl = uilabel(g,Text='Gain (dB)');
            lbl.Layout.Row = 2;
            lbl.Layout.Column = 1;
            app.UI.GainSpinner = uispinner(g,Value=40,Limits=[-30 60],Step=1, ...
                RoundFractionalValues='on');
            app.UI.GainSpinner.Layout.Row = 2;
            app.UI.GainSpinner.Layout.Column = 2;

            lbl = uilabel(g,Text='Capture (ms)');
            lbl.Layout.Row = 3;
            lbl.Layout.Column = 1;
            app.UI.DurationSpinner = uispinner(g,Value=900,Limits=[100 5000],Step=100, ...
                RoundFractionalValues='on');
            app.UI.DurationSpinner.Layout.Row = 3;
            app.UI.DurationSpinner.Layout.Column = 2;

            lbl = uilabel(g,Text='Packets/capture');
            lbl.Layout.Row = 4;
            lbl.Layout.Column = 1;
            app.UI.PacketsSpinner = uispinner(g,Value=8,Limits=[1 32],Step=1, ...
                RoundFractionalValues='on');
            app.UI.PacketsSpinner.Layout.Row = 4;
            app.UI.PacketsSpinner.Layout.Column = 2;

            canUseToolboxes = app.HasWLANToolbox && app.HasSPT;
            app.UI.ToolboxFreeCheck = uicheckbox(g,Text='Toolbox-free mode', ...
                Value=~canUseToolboxes, ...
                Tooltip=['ON: self-contained base-MATLAB nt* pipeline (ntChannelFrequency, ' ...
                'ntCaptureCSI, ntPSD, ntPeriodogram, ntResample). OFF: toolbox pipeline ' ...
                '(wlanChannelFrequency, captureCSIRFNM, pwelch, csi2periodogram, resample). ' ...
                'Forced ON when the WLAN or Signal Processing Toolbox is unavailable.'], ...
                ValueChangedFcn=@(~,~)onToolboxModeChanged(app));
            app.UI.ToolboxFreeCheck.Layout.Row = 5;
            app.UI.ToolboxFreeCheck.Layout.Column = [1 2];
            if ~canUseToolboxes
                % No toolbox pipeline to fall back to - the box stays checked.
                app.UI.ToolboxFreeCheck.Enable = false;
            end

            app.UI.ApplyBtn = uibutton(g,Text='Apply Config',ButtonPushedFcn=@(~,~)onApplyConfig(app));
            app.UI.ApplyBtn.Layout.Row = 6;
            app.UI.ApplyBtn.Layout.Column = [1 2];

            % Panel 3: Wi-Fi Scan
            p = uipanel(left,Title='Wi-Fi Scan');
            p.Layout.Row = 3;
            g = uigridlayout(p,[3 2]);
            g.RowHeight = {'fit','fit','fit'};
            g.ColumnWidth = {'1x','1x'};

            app.UI.ScanBtn = uibutton(g,Text='Scan Band',ButtonPushedFcn=@(~,~)onScan(app));
            app.UI.ScanBtn.Layout.Row = 1;
            app.UI.ScanBtn.Layout.Column = 1;
            app.UI.StopScanBtn = uibutton(g,Text='Stop',ButtonPushedFcn=@(~,~)onStopScan(app));
            app.UI.StopScanBtn.Layout.Row = 1;
            app.UI.StopScanBtn.Layout.Column = 2;

            app.UI.BestLabel = uilabel(g,Text='Best channel: -');
            app.UI.BestLabel.Layout.Row = 2;
            app.UI.BestLabel.Layout.Column = [1 2];

            app.UI.UseBestBtn = uibutton(g,Text='Use Best',ButtonPushedFcn=@(~,~)onUseBest(app));
            app.UI.UseBestBtn.Layout.Row = 3;
            app.UI.UseBestBtn.Layout.Column = [1 2];

            % Panel 4: Capture
            p = uipanel(left,Title='Capture');
            p.Layout.Row = 4;
            g = uigridlayout(p,[5 2]);
            g.RowHeight = {'fit','fit','fit','fit','fit'};
            g.ColumnWidth = {'1x','1x'};

            app.UI.SingleBtn = uibutton(g,Text='Single Capture & Plot', ...
                ButtonPushedFcn=@(~,~)onSingleCapture(app));
            app.UI.SingleBtn.Layout.Row = 1;
            app.UI.SingleBtn.Layout.Column = [1 2];

            lbl = uilabel(g,Text='Label');
            lbl.Layout.Row = 2;
            lbl.Layout.Column = 1;
            app.UI.LabelDropDown = uidropdown(g,Items={'NO-ACTIVITY','ACTIVITY'}, ...
                Value='NO-ACTIVITY',Editable='on');
            app.UI.LabelDropDown.Layout.Row = 2;
            app.UI.LabelDropDown.Layout.Column = 2;

            lbl = uilabel(g,Text='Target captures');
            lbl.Layout.Row = 3;
            lbl.Layout.Column = 1;
            app.UI.TargetSpinner = uispinner(g,Value=500,Limits=[1 10000],Step=50, ...
                RoundFractionalValues='on');
            app.UI.TargetSpinner.Layout.Row = 3;
            app.UI.TargetSpinner.Layout.Column = 2;

            app.UI.StartBtn = uibutton(g,Text='Start Dataset',ButtonPushedFcn=@(~,~)onStartDataset(app));
            app.UI.StartBtn.Layout.Row = 4;
            app.UI.StartBtn.Layout.Column = 1;
            app.UI.StopDatasetBtn = uibutton(g,Text='Stop',ButtonPushedFcn=@(~,~)onStopDataset(app));
            app.UI.StopDatasetBtn.Layout.Row = 4;
            app.UI.StopDatasetBtn.Layout.Column = 2;

            app.UI.ProgressLabel = uilabel(g,Text='0/500');
            app.UI.ProgressLabel.Layout.Row = 5;
            app.UI.ProgressLabel.Layout.Column = [1 2];

            % Panel 5: Log
            p = uipanel(left,Title='Log');
            p.Layout.Row = 5;
            g = uigridlayout(p,[1 1]);
            g.Padding = [4 4 4 4];
            app.UI.Log = uitextarea(g,Editable='off',FontName='Consolas',FontSize=11);
            app.UI.Log.Value = {''};

            % ---------------- Right column: 2x2 plot grid ----------------
            right = uigridlayout(main,[2 2]);
            right.Layout.Row = 1;
            right.Layout.Column = 2;

            ax = uiaxes(right);
            ax.Layout.Row = 1;
            ax.Layout.Column = 1;
            title(ax,'IQ Spectrum');
            xlabel(ax,'Frequency offset (MHz)');
            ylabel(ax,'PSD (dB/Hz)');
            grid(ax,'on');
            % 'replacechildren' keeps the titles/labels/grid across replots.
            ax.NextPlot = 'replacechildren';
            app.UI.AxPSD = ax;

            ax = uiaxes(right);
            ax.Layout.Row = 1;
            ax.Layout.Column = 2;
            title(ax,'Wi-Fi Scan - OFDM packets/channel');
            xlabel(ax,'2.4 GHz channel');
            ylabel(ax,'OFDM packets');
            ax.XTick = 1:13;
            ax.XLim = [0.4 13.6];
            grid(ax,'on');
            ax.NextPlot = 'replacechildren';
            app.UI.AxScan = ax;

            ax = uiaxes(right);
            ax.Layout.Row = 2;
            ax.Layout.Column = 1;
            title(ax,'CSI Magnitude');
            xlabel(ax,'Packets');
            ylabel(ax,'Subcarriers');
            ax.YDir = 'reverse'; % match imagesc orientation
            ax.NextPlot = 'replacechildren';
            colorbar(ax);
            app.UI.AxCSI = ax;

            ax = uiaxes(right);
            ax.Layout.Row = 2;
            ax.Layout.Column = 2;
            title(ax,'CSI Periodogram');
            xlabel(ax,'Temporal Index');
            ylabel(ax,'Spatial Index');
            ax.YDir = 'reverse';
            ax.NextPlot = 'replacechildren';
            clim(ax,[0 1]); % csi2periodogram output is normalized to [0, 1]
            colorbar(ax);
            app.UI.AxPeriodogram = ax;

            % Buttons that conflict with a running radio operation. The Stop
            % buttons and Ping (network-only, no radio contention) stay live.
            app.UI.BusyButtons = {app.UI.ProbeBtn,app.UI.RebootBtn,app.UI.ApplyBtn, ...
                app.UI.ScanBtn,app.UI.UseBestBtn,app.UI.SingleBtn,app.UI.StartBtn};
        end

        function onFigureClose(app)
        %onFigureClose Stop any running loop and tear the app down
            app.StopRequested = true;
            delete(app);
        end

        function ok = beginOp(app)
        %beginOp Refuse to start an operation while another one runs
            ok = ~app.Busy;
            if ~ok
                logMsg(app,'Another operation is already running - use Stop first.');
            end
        end

        function setBusy(app,tf)
        %setBusy Toggle the Busy flag and enable/disable conflicting buttons
            app.Busy = tf;
            for k = 1:numel(app.UI.BusyButtons)
                b = app.UI.BusyButtons{k};
                if isvalid(b)
                    b.Enable = ~tf;
                end
            end
            drawnow limitrate
        end

        function endBusy(app)
        %endBusy onCleanup target: clear Busy even if the operation errored
            if isvalid(app)
                setBusy(app,false);
            end
        end

        function tf = radioReady(app)
        %radioReady Check that a receiver exists and the RFNM answers a probe
            tf = false;
            if isempty(app.RX)
                logMsg(app,'No radio configured yet - set channel/gain and click [Apply Config].');
                return
            end
            if ~hRFNMReceiver.isConnected(app.RX.ExecutablePath)
                logMsg(app,['RFNM did not respond to a USB probe. Check the USB 3.0 cable ' ...
                    '(the board IP is management-only), close other SDR apps, and note the ' ...
                    'radio takes ~60-80 s after boot before the first capture works.']);
                return
            end
            tf = true;
        end

        % ------------------- Mode-routed processing steps -------------------
        % Every toolbox-dependent function below is reached ONLY through
        % feval inside the toolbox branch, so dependency analysis of this
        % file (matlab.codetools.requiredFilesAndProducts) reports base
        % MATLAB only; the nt* base-MATLAB helpers are called directly.

        function name = pipelineName(app)
        %pipelineName Short pipeline description for log messages
            if toolboxFreeMode(app)
                name = 'toolbox-free nt*';
            else
                name = 'toolbox';
            end
        end

        function f = channelFrequency(app,ch)
        %channelFrequency Center frequency of 2.4 GHz channel(s) 1-13, in Hz
        %   Both branches are 2.4 GHz-only by construction, preserving the
        %   app's structural protection against the 5 GHz wedge hazard.
            if toolboxFreeMode(app)
                f = ntChannelFrequency(ch);
            else
                f = feval('wlanChannelFrequency',ch,2.4); %#ok<FVAL> intentional, see comment above
            end
        end

        function [csi,ts] = captureSegmentedCSI(app,captureDuration,numPackets)
        %captureSegmentedCSI One segmented CSI extraction via the active mode
        %   Both branches return 52-by-K complex CSI (subcarriers -26..-1,
        %   1..26 low-to-high), one column per time segment that contained
        %   a non-HT OFDM packet, K <= numPackets.
            if toolboxFreeMode(app)
                [csi,ts] = ntCaptureCSI(app.RX,captureDuration,numPackets);
            else
                [csi,ts] = feval('captureCSIRFNM',1,1,app.RX,captureDuration,numPackets, ...
                    'ExtractOnlySpecificPacket',false,'DisplayCaptureStatus',false); %#ok<FVAL> intentional
            end
        end

        function logModeStatus(app)
        %logModeStatus Log which processing pipeline is currently active
            if toolboxFreeMode(app)
                logMsg(app,['Toolbox-free mode ON: base-MATLAB pipeline (ntChannelFrequency, ' ...
                    'ntCaptureCSI, ntPSD, ntPeriodogram, ntResample).']);
            else
                logMsg(app,['Toolbox-free mode OFF: toolbox pipeline (wlanChannelFrequency, ' ...
                    'captureCSIRFNM, pwelch, csi2periodogram, resample).']);
            end
        end

        function plotPSD(app,y)
        %plotPSD Centered Welch PSD of the captured IQ on the spectrum axes
            fs = app.RX.SampleRate;
            seg = min(1024,numel(y));
            if toolboxFreeMode(app)
                [pxxDb,f] = ntPSD(double(y),fs,seg);
            else
                [pxx,f] = feval('pwelch',double(y),feval('hann',seg),[],[],fs,'centered'); %#ok<FVAL> intentional
                pxxDb = 10*log10(pxx);
            end
            plot(app.UI.AxPSD,f/1e6,pxxDb);
        end

        function plotCSI(app,csi)
        %plotCSI Show CSI magnitude and its normalized periodogram
            mag = abs(csi);
            imagesc(app.UI.AxCSI,mag);
            if size(mag,2) >= 2
                % ntPeriodogram drops the DC row/column, so a single-packet
                % capture has no meaningful periodogram. The CSI periodogram
                % image uses the self-contained nt* implementation
                % unconditionally in this release.
                imagesc(app.UI.AxPeriodogram,ntPeriodogram(mag));
            end
            drawnow limitrate
        end

        function saveCheckpoint(app,ckpt,data,labels,timestamps)
        %saveCheckpoint Save the dataset variables; log instead of throwing
            try
                save(ckpt,'data','labels','timestamps');
            catch err
                logMsg(app,sprintf('Checkpoint save failed: %s',err.message));
            end
        end

    end

    methods (Static, Access = private)

        function txt = formatDeviceInfo(device)
        %formatDeviceInfo Motherboard serial + daughterboard names, defensively
        %   The probe JSON layout is firmware-defined, so every field access
        %   is optional; whatever is found is shown and the rest is skipped.
            serialTxt = "";
            boardsTxt = "";
            try
                mb = [];
                if isfield(device,'motherboard')
                    mb = device.motherboard;
                end
                serialTxt = WirelessSensingApp.firstField(mb, ...
                    ["serial","serial_number","sn"]);
                if serialTxt == ""
                    serialTxt = WirelessSensingApp.firstField(device, ...
                        ["serial","serial_number"]);
                end
                names = strings(0,1);
                if isfield(device,'daughterboards')
                    db = device.daughterboards;
                    if isstruct(db)
                        db = num2cell(db);
                    elseif ~iscell(db)
                        db = {db};
                    end
                    for k = 1:numel(db)
                        nm = WirelessSensingApp.firstField(db{k}, ...
                            ["user_readable_name","name","board","model"]);
                        if nm ~= ""
                            names(end+1,1) = nm; %#ok<AGROW>
                        end
                    end
                end
                boardsTxt = strjoin(names,", ");
            catch
                % Unexpected probe layout - fall through to the fallback text
            end
            parts = strings(0,1);
            if serialTxt ~= ""
                parts(end+1,1) = "Serial: " + serialTxt;
            end
            if boardsTxt ~= ""
                parts(end+1,1) = "Boards: " + boardsTxt;
            end
            if isempty(parts)
                txt = 'Device connected (details not reported by probe)';
            else
                txt = char(strjoin(parts," | "));
            end
        end

        function val = firstField(s,names)
        %firstField First nonempty text/scalar value among candidate fields
            val = "";
            if ~isstruct(s)
                return
            end
            for nm = names
                if isfield(s,nm)
                    v = s.(nm);
                    if (ischar(v) || isstring(v)) && strlength(string(v)) > 0
                        val = string(v);
                        return
                    elseif isnumeric(v) && isscalar(v)
                        val = string(v);
                        return
                    end
                end
            end
        end

        function name = sanitizeLabel(label)
        %sanitizeLabel Lowercased, filename-safe form of a dataset label
            name = char(regexprep(lower(strtrim(string(label))),'[^a-z0-9_\-]','-'));
            if isempty(name)
                name = 'unlabeled';
            end
        end

    end

end
