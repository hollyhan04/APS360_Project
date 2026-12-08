function runFaultSweep14(numCases, options)
% runFaultSweep14  Simulate labeled faults on the IEEE 14-bus model (final test set).
%
%   runFaultSweep14(numCases) plans numCases fault cases with balanced classes
%   (AG, BG, CG, AB, BC, CA, ABG, BCG, CAG, ABC, NF), simulates each one on
%   IEEE14BusFaults.slx (built by buildFaultModel14), and writes the dataset in
%   the same format as runFaultSweep:
%
%     cases.csv, sweep_settings.json, index.csv, failures.csv
%     waveforms/case_NNNNNN.csv   time_s, Va Vb Vc (V), Ia Ib Ic (A) from the
%                                 relay at the sending end of the faulted line
%
%   By default each case draws its settings from the same ranges as the
%   9-bus training data (fault position, load level, inception angle, fault
%   and ground resistance), so the only change is the grid. Faults are spread
%   over all 15 transmission lines. NF cases save a window from a random line.
%
%   This set is for final testing only: build it after every model and
%   hyperparameter choice is frozen, and do not tune on it.
%
%   Rerunning with the same arguments skips finished cases. Create a file
%   named STOP in the output folder to stop after the current case.
%
%   Name-value options (defaults match runFaultSweep):
%     ModelFile             Fault model (default "IEEE14BusFaults.slx")
%     OutputFolder          Dataset folder (default "dataset_ieee14")
%     Seed                  Random seed for the case plan (default 1414)
%     FaultPositions        (default 0.1:0.2:0.9)
%     LoadLevels            (default [0.85 0.925 1 1.075 1.15])
%     FaultResistanceRange  Ohms, log-uniform (default [0.01 20])
%     GroundResistanceRange Ohms, log-uniform (default [0.01 300])
%     PreFaultCycles        (default 1)
%     PostFaultCycles       (default 2)
%
%   Example:
%     buildFaultModel14("ieee14_package/Fourteen_bus.mdl", "IEEE14BusFaults.slx")
%     runFaultSweep14(22)                  % smoke test, two cases per class
%     runFaultSweep14(1100)                % final test set, 100 cases per class

    arguments
        numCases (1,1) double {mustBeInteger, mustBePositive}
        options.ModelFile (1,1) string {mustBeFile} = "IEEE14BusFaults.slx"
        options.OutputFolder (1,1) string = "dataset_ieee14"
        options.Seed (1,1) double {mustBeInteger, mustBeNonnegative} = 1414
        options.FaultPositions (1,:) double {mustBeInRange(options.FaultPositions, 0, 1, "exclusive")} = 0.1:0.2:0.9
        options.LoadLevels (1,:) double {mustBePositive} = [0.85 0.925 1 1.075 1.15]
        options.FaultResistanceRange (1,2) double {mustBePositive} = [0.01 20]
        options.GroundResistanceRange (1,2) double {mustBePositive} = [0.01 300]
        options.PreFaultCycles (1,1) double {mustBeInteger, mustBePositive} = 1
        options.PostFaultCycles (1,1) double {mustBeInteger, mustBePositive} = 2
    end

    [~, model] = fileparts(options.ModelFile);
    load_system(options.ModelFile);
    restoreModel = onCleanup(@() closeModel(model));
    modelWorkspace = get_param(model, "ModelWorkspace");
    sampleTime = evalin(modelWorkspace, "Ts");
    samplesPerCycle = round(1/(60*sampleTime));
    sites = faultSiteNames(model);

    waveformFolder = fullfile(options.OutputFolder, "waveforms");
    if ~isfolder(waveformFolder)
        mkdir(waveformFolder);
    end

    cases = loadOrPlanCases(numCases, options, sites, samplesPerCycle, sampleTime);
    indexFile = fullfile(options.OutputFolder, "index.csv");
    failureFile = fullfile(options.OutputFolder, "failures.csv");
    stopFile = fullfile(options.OutputFolder, "STOP");
    remaining = cases(~ismember(cases.caseId, finishedCaseIds(indexFile)), :);
    fprintf("%d of %d cases left to simulate.\n", height(remaining), height(cases));
    if height(remaining) == 0
        return
    end

    preSamples = options.PreFaultCycles*samplesPerCycle;
    postSamples = options.PostFaultCycles*samplesPerCycle;
    stopTime = (max(cases.startSample) + postSamples + 1)*sampleTime;
    sweepTimer = tic();
    for k = 1:height(remaining)
        caseRow = remaining(k, :);
        try
            simulationOutput = sim(buildSimulationInput(model, caseRow, sites, sampleTime, stopTime));
            if ~isempty(simulationOutput.ErrorMessage)
                error("runFaultSweep14:simulationFailed", "%s", simulationOutput.ErrorMessage);
            end
            waveform = extractWindow(simulationOutput, caseRow, preSamples, postSamples, sampleTime);
            waveformFile = fullfile("waveforms", sprintf("case_%06d.csv", caseRow.caseId));
            writetable(waveform, fullfile(options.OutputFolder, waveformFile));
            row = removevars(caseRow, "startSample");
            row.file = waveformFile;
            writetable(row, indexFile, WriteMode="append");
        catch simulationError
            if simulationError.identifier == "MATLAB:interrupt"
                fprintf("Sweep stopped by Ctrl+C. Rerun the same command to continue.\n");
                return
            end
            warning("runFaultSweep14:caseSkipped", "Case %d failed and was skipped: %s", ...
                caseRow.caseId, simulationError.message);
            writetable(table(caseRow.caseId, string(simulationError.message), ...
                VariableNames=["caseId", "message"]), failureFile, WriteMode="append");
        end

        secondsPerCase = toc(sweepTimer)/k;
        fprintf("  case %6d  %-3s %s  (%d/%d, %.1f s/case, about %.1f h left)\n", ...
            caseRow.caseId, caseRow.label, caseRow.faultLine, k, height(remaining), ...
            secondsPerCase, secondsPerCase*(height(remaining) - k)/3600);
        if isfile(stopFile)
            delete(stopFile);
            fprintf("Sweep stopped by the STOP file. Rerun the same command to continue.\n");
            return
        end
    end
    fprintf("Sweep finished in %.1f min. Index: %s\n", toc(sweepTimer)/60, indexFile);
end

function cases = loadOrPlanCases(numCases, options, sites, samplesPerCycle, sampleTime)
% loadOrPlanCases  Reuse an existing case plan or draw a new one.
    planFile = fullfile(options.OutputFolder, "cases.csv");
    settingsFile = fullfile(options.OutputFolder, "sweep_settings.json");
    settings = rmfield(options, ["ModelFile", "OutputFolder"]);
    settings.NumCases = numCases;
    settingsText = jsonencode(settings, PrettyPrint=true);
    if isfile(planFile)
        if ~isfile(settingsFile) || ~isequal(jsondecode(fileread(settingsFile)), jsondecode(settingsText))
            error("runFaultSweep14:planMismatch", ...
                "%s was planned with different settings. Use a new OutputFolder.", options.OutputFolder);
        end
        cases = readtable(planFile, TextType="string");
        return
    end

    randomStream = RandStream("mt19937ar", Seed=options.Seed);
    classes = faultClasses();
    classIndex = mod(randperm(randomStream, numCases) - 1, height(classes)) + 1;
    caseId = (1:numCases)';
    label = classes.label(classIndex);
    faultLine = reshape(sites(randi(randomStream, numel(sites), numCases, 1)), [], 1);
    faultPosition = reshape(options.FaultPositions(randi(randomStream, ...
        numel(options.FaultPositions), numCases, 1)), [], 1);
    loadScale = reshape(options.LoadLevels(randi(randomStream, ...
        numel(options.LoadLevels), numCases, 1)), [], 1);
    inceptionSample = randi(randomStream, samplesPerCycle, numCases, 1) - 1;
    inceptionAngleDeg = 360*inceptionSample/samplesPerCycle;
    startSample = 2*samplesPerCycle + inceptionSample;
    faultStartTime = startSample*sampleTime;
    faultResistance = logUniform(randomStream, options.FaultResistanceRange, numCases);
    groundResistance = logUniform(randomStream, options.GroundResistanceRange, numCases);
    groundResistance(classes.flags(classIndex, 4) == 0) = NaN;
    faultResistance(label == "NF") = NaN;

    cases = table(caseId, label, faultLine, faultPosition, loadScale, inceptionAngleDeg, ...
        faultStartTime, startSample, faultResistance, groundResistance);
    writetable(cases, planFile);
    writelines(settingsText, settingsFile);
end

function simulationInput = buildSimulationInput(model, caseRow, sites, sampleTime, stopTime)
% buildSimulationInput  Load level, fault point, and fault settings for one case.
    simulationInput = Simulink.SimulationInput(model);
    simulationInput = simulationInput.setModelParameter(StopTime=string(stopTime));
    simulationInput = simulationInput.setVariable("loadScale", caseRow.loadScale, Workspace=model);
    for site = sites
        simulationInput = simulationInput.setVariable("faultPosition_" + site, ...
            caseRow.faultPosition, Workspace=model);
    end
    if caseRow.label == "NF"
        return
    end
    classes = faultClasses();
    flags = classes.flags(classes.label == caseRow.label, :);
    onOff = ["off", "on"];
    groundResistance = caseRow.groundResistance;
    if isnan(groundResistance)
        groundResistance = 1;
    end
    % Half a step early so the first faulted sample is exactly startSample.
    startTime = (caseRow.startSample - 0.5)*sampleTime;
    faultBlock = model + "/" + caseRow.faultLine + "  Fault site/Fault";
    simulationInput = simulationInput.setBlockParameter( ...
        faultBlock, "FaultA", onOff(flags(1) + 1), ...
        faultBlock, "FaultB", onOff(flags(2) + 1), ...
        faultBlock, "FaultC", onOff(flags(3) + 1), ...
        faultBlock, "GroundFault", onOff(flags(4) + 1), ...
        faultBlock, "SwitchTimes", sprintf("[%.12g 10]", startTime), ...
        faultBlock, "FaultResistance", sprintf("%.12g", caseRow.faultResistance), ...
        faultBlock, "GroundResistance", sprintf("%.12g", groundResistance));
end

function waveform = extractWindow(simulationOutput, caseRow, preSamples, postSamples, sampleTime)
% extractWindow  Cut the relay window around inception for the case's line.
    voltage = squeeze(simulationOutput.get("v_" + caseRow.faultLine));
    current = squeeze(simulationOutput.get("i_" + caseRow.faultLine));
    rows = (caseRow.startSample - preSamples + 1):(caseRow.startSample + postSamples);
    time_s = ((rows - 1)' - caseRow.startSample)*sampleTime;
    waveform = table(time_s, voltage(rows, 1), voltage(rows, 2), voltage(rows, 3), ...
        current(rows, 1), current(rows, 2), current(rows, 3), ...
        VariableNames=["time_s", "Va", "Vb", "Vc", "Ia", "Ib", "Ic"]);
end

function classes = faultClasses()
% faultClasses  Fault labels and which of [a b c ground] each one involves.
    label = ["AG"; "BG"; "CG"; "AB"; "BC"; "CA"; "ABG"; "BCG"; "CAG"; "ABC"; "NF"];
    flags = [1 0 0 1; 0 1 0 1; 0 0 1 1; 1 1 0 0; 0 1 1 0; 1 0 1 0; ...
        1 1 0 1; 0 1 1 1; 1 0 1 1; 1 1 1 0; 0 0 0 0];
    classes = table(label, flags);
end

function sites = faultSiteNames(model)
% faultSiteNames  Line tags of the fault sites built by buildFaultModel14.
    blocks = find_system(model, SearchDepth=1, Regexp="on", Name="^L\d{4}  Fault site$");
    sites = sort(string(regexp(blocks, "L\d{4}", "match", "once")))';
end

function values = logUniform(randomStream, range, count)
    logRange = log10(range);
    values = 10.^(logRange(1) + (logRange(2) - logRange(1))*rand(randomStream, count, 1));
end

function ids = finishedCaseIds(indexFile)
    ids = zeros(0, 1);
    if isfile(indexFile)
        ids = readtable(indexFile, TextType="string").caseId;
    end
end

function closeModel(model)
    if bdIsLoaded(model)
        close_system(model, 0);
    end
end
