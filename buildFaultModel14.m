function buildFaultModel14(sourceModelFile, targetModelFile, options)
% buildFaultModel14  Create a fault-ready IEEE 14-bus model for final testing.
%
%   buildFaultModel14(sourceModelFile, targetModelFile) copies the IEEE 14-bus
%   Specialized Power Systems model (Fourteen_bus.mdl from the
%   ieee_14_bus-1.0.0 package) and converts it so its relay windows match the
%   9-bus dataset made by buildFaultModel and runFaultSweep:
%
%     * 60 Hz and physical units. The package model is per-unit at 50 Hz.
%       Everything is put on one 230 kV, 100 MVA base (the 9-bus transmission
%       voltage), so voltages are in volts and currents in amperes.
%     * Sources keep the IEEE 14-bus voltage magnitudes and get the IEEE
%       load-flow angles. Their internal impedance is set by
%       SourceShortCircuitMVA and SourceXR instead of the package defaults.
%     * The 15 transmission lines are rebuilt from the IEEE R, X, B data.
%       The package models line charging as a series capacitor, which cancels
%       most of the line reactance, and has no zero-sequence impedance.
%       Lines with charging become Three-Phase PI Section Lines; lines without
%       charging become Three-Phase Mutual Inductance Z1-Z0 blocks. Both use
%       the zero-sequence ratios of the 9-bus lines (R0/R1, L0/L1, C0/C1).
%     * Transformer branches and loads keep their IEEE per-unit values,
%       converted to ohms, henries, and watts.
%
%   Each transmission line is replaced by a subsystem labeled
%   "<tag>  Fault site" (tag "L0102" for the line from bus 1 to bus 2) that
%   holds a relay at the sending end, a near section, a Three-Phase Fault
%   block at the fault point, and a far section. The fault point is the
%   model-workspace variable faultPosition_<tag> (fraction of the line from
%   the relay end). Fault phases and resistances are block parameters that
%   runFaultSweep14 sets for each case; all faults start disabled.
%
%   The relay logs phase-to-ground voltages and line currents with To
%   Workspace blocks v_<tag> and i_<tag> at Ts = 1/(60*SamplesPerCycle).
%   Loads are scaled together by the model-workspace variable loadScale.
%
%   Name-value options:
%     SamplesPerCycle       Samples per 60 Hz cycle used for Ts (default 64)
%     BaseVoltage           Line-to-line base voltage in volts (default 230e3)
%     BasePower             Three-phase base power in VA (default 100e6)
%     SourceShortCircuitMVA Short-circuit level of each source (default 2000)
%     SourceXR              X/R ratio of each source (default 10)
%     SolverStepsPerSample  Discrete solver steps per logged sample (default 8,
%                           a 32.6 us step)
%
%   Example:
%     buildFaultModel14("ieee14_package/Fourteen_bus.mdl", "IEEE14BusFaults.slx")

    arguments
        sourceModelFile (1,1) string {mustBeFile}
        targetModelFile (1,1) string
        options.SamplesPerCycle (1,1) double {mustBeInteger, mustBePositive} = 64
        options.BaseVoltage (1,1) double {mustBePositive} = 230e3
        options.BasePower (1,1) double {mustBePositive} = 100e6
        options.SourceShortCircuitMVA (1,1) double {mustBePositive} = 2000
        options.SourceXR (1,1) double {mustBePositive} = 10
        options.SolverStepsPerSample (1,1) double {mustBeInteger, mustBePositive} = 8
    end

    [~, sourceModel] = fileparts(sourceModelFile);
    [targetFolder, targetModel] = fileparts(targetModelFile);
    if targetFolder == ""
        targetFolder = pwd();
    end
    targetPath = fullfile(targetFolder, targetModel + ".slx");
    for name = [sourceModel, targetModel]
        if bdIsLoaded(name)
            close_system(name, 0);
        end
    end
    load_system(sourceModelFile);
    save_system(sourceModel, targetPath);   % the loaded copy is now targetModel
    model = targetModel;

    frequency = 60;
    sampleTime = 1/(frequency*options.SamplesPerCycle);
    baseImpedance = options.BaseVoltage^2/options.BasePower;
    set_param(model, PreLoadFcn=sprintf("Ts = %.12g;", sampleTime));
    modelWorkspace = get_param(model, "ModelWorkspace");
    assignin(modelWorkspace, "Ts", sampleTime);
    assignin(modelWorkspace, "f0", frequency);
    assignin(modelWorkspace, "Vbase", options.BaseVoltage);
    assignin(modelWorkspace, "Sbase", options.BasePower);
    assignin(modelWorkspace, "Zbase", baseImpedance);
    assignin(modelWorkspace, "loadScale", 1);

    convertSources(model, options);
    convertTransformers(model);
    convertLoads(model);
    lines = convertBranches(model);
    for k = 1:height(lines)
        lines.lengthKm(k) = addFaultSite(model, lines(k, :), modelWorkspace, baseImpedance, frequency);
    end
    close_system("faultSiteTemplate14", 0);
    terminateBusMeters(model);

    % Fixed-step discrete solution: with near-zero fault resistances the
    % package's variable-step continuous solver takes minutes per case.
    solverStep = sampleTime/options.SolverStepsPerSample;
    powergui = find_system(model, SearchDepth=1, MaskType="PSB option menu block");
    set_param(powergui{1}, SimulationMode="Discrete", SampleTime=sprintf("%.12g", solverStep));
    set_param(model, Solver="FixedStepDiscrete", FixedStep=sprintf("%.12g", solverStep), ...
        StopTime="0.1", ReturnWorkspaceOutputs="on", SaveTime="on", ...
        SaveOutput="off", SaveState="off", SignalLogging="off");
    save_system(model, targetPath);
    fprintf("Saved %s with %d fault sites (Ts = 1/%d s).\n", targetPath, ...
        height(lines), round(1/sampleTime));
    disp(lines(:, ["tag", "sendingBus", "receivingBus", "R", "X", "B", "lengthKm"]));
end

% ---------------------------------------------------------------------------
% Network conversion

function convertSources(model, options)
% convertSources  Physical-unit 60 Hz sources with IEEE 14-bus load-flow angles.
    ieeeAngleDeg = containers.Map([1 2 3 6 8], [0 -4.98 -12.72 -14.22 -13.36]);
    sources = find_system(model, SearchDepth=1, MaskType="Three-Phase Source");
    for k = 1:numel(sources)
        transformer = neighbours(sources{k}, "Three-Phase Transformer (Two Windings)");
        bus = busesOnBlock(transformer{1});
        voltagePu = evalNumber(get_param(sources{k}, "Voltage"));
        % The -30 degrees cancel the delta-wye shift of the unit transformer.
        set_param(sources{k}, Voltage=sprintf("%g*Vbase", voltagePu), Frequency="f0", ...
            PhaseAngle=sprintf("%g", -30 + ieeeAngleDeg(bus)), NonIdealSource="on", ...
            SpecifyImpedance="off", ShortCircuitLevel=sprintf("%g", options.SourceShortCircuitMVA*1e6), ...
            BaseVoltage="Vbase", XRratio=sprintf("%g", options.SourceXR));
    end
end

function convertTransformers(model)
% convertTransformers  Put the source transformers on the system base.
    transformers = find_system(model, SearchDepth=1, MaskType="Three-Phase Transformer (Two Windings)");
    for k = 1:numel(transformers)
        set_param(transformers{k}, UNITS="pu", NominalPower="[Sbase f0]", ...
            Winding1="[Vbase 0.002 0.08]", Winding2="[Vbase 0.002 0.08]");
    end
end

function convertLoads(model)
% convertLoads  Per-unit P and Q to watts and vars, scaled by loadScale.
    loads = find_system(model, SearchDepth=1, MaskType="Three-Phase Series RLC Load");
    for k = 1:numel(loads)
        settings = {"NominalVoltage", "Vbase", "NominalFrequency", "f0"};
        for parameter = ["ActivePower", "InductivePower", "CapacitivePower"]
            value = evalNumber(get_param(loads{k}, parameter));
            settings = [settings, {parameter, sprintf("%g*Sbase*loadScale", value)}]; %#ok<AGROW>
        end
        set_param(loads{k}, settings{:});
    end
end

function lines = convertBranches(model)
% convertBranches  Convert transformer branches; return the transmission lines.
    branches = find_system(model, SearchDepth=1, MaskType="Three-Phase Series RLC Branch");
    block = strings(0, 1); tag = strings(0, 1);
    sendingBus = zeros(0, 1); receivingBus = zeros(0, 1);
    R = zeros(0, 1); X = zeros(0, 1); B = zeros(0, 1);
    for k = 1:numel(branches)
        packageFrequency = 50;
        reactance = evalNumber(get_param(branches{k}, "Inductance"))*2*pi*packageFrequency;
        type = string(get_param(branches{k}, "BranchType"));
        if type == "L"
            % Transformer between two buses: keep its series reactance.
            set_param(branches{k}, Inductance=sprintf("%g*Zbase/(2*pi*f0)", reactance));
            continue
        end
        leftBus = busOnSide(branches{k}, "LConn1");
        rightBus = busOnSide(branches{k}, "RConn1");
        susceptance = 0;
        if type == "RLC"
            % The package stores line charging B as a series C = 1/(B*w).
            susceptance = 1/(evalNumber(get_param(branches{k}, "Capacitance"))*2*pi*packageFrequency);
        end
        block(end+1, 1) = string(branches{k}); %#ok<AGROW>
        tag(end+1, 1) = sprintf("L%02d%02d", min(leftBus, rightBus), max(leftBus, rightBus)); %#ok<AGROW>
        sendingBus(end+1, 1) = leftBus; %#ok<AGROW>
        receivingBus(end+1, 1) = rightBus; %#ok<AGROW>
        R(end+1, 1) = evalNumber(get_param(branches{k}, "Resistance")); %#ok<AGROW>
        X(end+1, 1) = reactance; %#ok<AGROW>
        B(end+1, 1) = susceptance; %#ok<AGROW>
    end
    lines = table(block, tag, sendingBus, receivingBus, R, X, B);
    lines.lengthKm = zeros(height(lines), 1);
    lines = sortrows(lines, "tag");
    if height(lines) ~= 15
        error("buildFaultModel14:lineCount", "Expected 15 transmission lines but found %d.", height(lines));
    end
end

% ---------------------------------------------------------------------------
% Fault sites

function lengthKm = addFaultSite(model, line, modelWorkspace, baseImpedance, frequency)
% addFaultSite  Replace one line with relay, near section, fault, far section.
    tag = line.tag;
    % Sequence ratios and reactance per km of the 9-bus Simscape lines
    % (R = 0.199333, Rm = 0.093533 ohm/km; L = 2.9658, M = 0.5803 mH/km;
    % Cl = 3.300, Cg = 7.751 nF/km).
    ratioR = (0.199333 + 3*0.093533)/0.199333;
    ratioL = (2.9658e-3 + 2*0.5803e-3)/(2.9658e-3 - 0.5803e-3);
    ratioC = 7.751e-9/(7.751e-9 + 3*3.300e-9);
    reactancePerKm = 2*pi*frequency*(2.9658e-3 - 0.5803e-3);

    resistanceOhm = line.R*baseImpedance;
    reactanceOhm = line.X*baseImpedance;
    lengthKm = reactanceOhm/reactancePerKm;
    if line.B > 0
        % Keep both modes of the PI section slower than light: shorten the
        % line (same totals, larger per-km values) when the IEEE B is small.
        totalL1 = reactanceOhm/(2*pi*frequency);
        totalC1 = line.B/baseImpedance/(2*pi*frequency);
        maxSpeedKmPerS = 2.9e5;
        lengthKm = min(lengthKm, maxSpeedKmPerS*sqrt(min(totalL1*totalC1, ...
            ratioL*totalL1*ratioC*totalC1)));
    end
    r1 = resistanceOhm/lengthKm;
    l1 = reactanceOhm/(2*pi*frequency)/lengthKm;
    c1 = line.B/baseImpedance/(2*pi*frequency)/lengthKm;
    assignin(modelWorkspace, "lineLength_" + tag, lengthKm);
    assignin(modelWorkspace, "faultPosition_" + tag, 0.5);

    % replace_block keeps the line's wiring: the template has the same three
    % left and three right physical ports as the RLC branch it replaces.
    replaced = replace_block(model, "Name", get_param(line.block, "Name"), ...
        templateBlock(), "noprompt");
    siteBlock = get_param(replaced{1}, "Handle");
    set_param(siteBlock, LinkStatus="none");
    set_param(siteBlock, Name=tag + "  Fault site");
    sitePath = string(getfullname(siteBlock));

    phases = ["A", "B", "C"];
    leftPorts = zeros(1, 3); rightPorts = zeros(1, 3);
    for k = 1:3
        leftPorts(k) = innerPort(sitePath + "/" + phases(k) + "1");
        rightPorts(k) = innerPort(sitePath + "/" + phases(k) + "2");
    end

    relay = add_block("spsThreePhaseVIMeasurementLib/Three-Phase" + newline + "V-I Measurement", ...
        sitePath + "/Relay", Position=[120, 30, 170, 150]);
    set_param(relay, VoltageMeasurement="phase-to-ground", CurrentMeasurement="yes", ...
        Vpu="off", Ipu="off", SetLabelV="off", SetLabelI="off");
    lengthNear = sprintf("lineLength_%s*faultPosition_%s", tag, tag);
    lengthFar = sprintf("lineLength_%s*(1 - faultPosition_%s)", tag, tag);
    if line.B > 0
        library = "spsThreePhasePISectionLineLib/Three-Phase" + newline + "PI Section Line";
        sectionSettings = @(lengthExpr) {"Frequency", "f0", ...
            "Resistances", sprintf("[%.10g %.10g]", r1, ratioR*r1), ...
            "Inductances", sprintf("[%.10g %.10g]", l1, ratioL*l1), ...
            "Capacitances", sprintf("[%.10g %.10g]", c1, ratioC*c1), "Length", lengthExpr};
    else
        library = "spsThreePhaseMutualInductanceZ1Z0Lib/Three-Phase" + newline + ...
            "Mutual Inductance" + newline + "Z1-Z0";
        sectionSettings = @(lengthExpr) { ...
            "PositiveSequence", sprintf("[%.10g %.10g]*%s", r1, l1, lengthExpr), ...
            "ZeroSequence", sprintf("[%.10g %.10g]*%s", ratioR*r1, ratioL*l1, lengthExpr)};
    end
    near = add_block(library, sitePath + "/Near section", Position=[300, 30, 360, 150]);
    settings = sectionSettings(lengthNear);
    set_param(near, settings{:});
    far = add_block(library, sitePath + "/Far section", Position=[560, 30, 620, 150]);
    settings = sectionSettings(lengthFar);
    set_param(far, settings{:});
    fault = add_block("spsThreePhaseFaultLib/Three-Phase Fault", sitePath + "/Fault", ...
        Position=[440, 230, 490, 330]);
    set_param(fault, FaultA="off", FaultB="off", FaultC="off", GroundFault="off", ...
        External="off", InitialStates="0", SwitchTimes="[1 2]", ...
        FaultResistance="1", GroundResistance="1", Measurements="None");

    relayPorts = get_param(relay, "PortHandles");
    nearPorts = get_param(near, "PortHandles");
    farPorts = get_param(far, "PortHandles");
    faultPorts = get_param(fault, "PortHandles");
    for k = 1:3
        add_line(sitePath, leftPorts(k), relayPorts.LConn(k), autorouting="on");
        add_line(sitePath, relayPorts.RConn(k), nearPorts.LConn(k), autorouting="on");
        add_line(sitePath, nearPorts.RConn(k), farPorts.LConn(k), autorouting="on");
        add_line(sitePath, nearPorts.RConn(k), faultPorts.LConn(k), autorouting="on");
        add_line(sitePath, farPorts.RConn(k), rightPorts(k), autorouting="on");
    end
    logSignal(sitePath, relayPorts.Outport(1), "v_" + tag, [220, 170]);
    logSignal(sitePath, relayPorts.Outport(2), "i_" + tag, [220, 220]);
end

function port = addConnectionPort(system, name, side, topLeft)
% addConnectionPort  Add a physical subsystem port and return its inner port.
    portBlock = add_block("nesl_utility/Connection Port", system + "/" + name, ...
        Position=[topLeft, topLeft + [30, 16]]);
    set_param(portBlock, Side=side);
    ports = get_param(portBlock, "PortHandles");
    port = [ports.LConn, ports.RConn];
end

function logSignal(system, outport, variableName, topLeft)
% logSignal  Log a measurement output at Ts in SI units.
    sink = add_block("simulink/Sinks/To Workspace", system + "/Log " + variableName, ...
        Position=[topLeft, topLeft + [70, 24]]);
    set_param(sink, VariableName=variableName, SaveFormat="Array", SampleTime="Ts");
    sinkPorts = get_param(sink, "PortHandles");
    add_line(system, outport, sinkPorts.Inport(1), autorouting="on");
end

% ---------------------------------------------------------------------------
% Wiring helpers

function block = templateBlock()
% templateBlock  Library subsystem with ports A1 B1 C1 (left) and A2 B2 C2 (right).
    library = "faultSiteTemplate14";
    block = library + "/Fault site";
    if bdIsLoaded(library)
        return
    end
    new_system(library, "Library");
    site = add_block("simulink/Ports & Subsystems/Subsystem", block, Position=[100, 100, 200, 220]);
    Simulink.SubSystem.deleteContents(site);
    phases = ["A", "B", "C"];
    for k = 1:3
        addConnectionPort(block, phases(k) + "1", "Left", [20, 40 + 40*(k - 1)]);
    end
    for k = 1:3
        addConnectionPort(block, phases(k) + "2", "Right", [760, 40 + 40*(k - 1)]);
    end
    % replace_block needs the library on disk; keep it out of the project.
    folder = tempname();
    mkdir(folder);
    save_system(library, fullfile(folder, library + ".slx"));
    addpath(folder);
end

function port = innerPort(portBlock)
% innerPort  Physical port handle of a Connection Port block.
    ports = get_param(portBlock, "PortHandles");
    port = [ports.LConn, ports.RConn];
end

function terminateBusMeters(model)
% terminateBusMeters  End the unused outputs of the package's bus measurements.
    meters = find_system(model, SearchDepth=1, MaskType="Three-Phase VI Measurement");
    for k = 1:numel(meters)
        ports = get_param(meters{k}, "PortHandles");
        position = get_param(meters{k}, "Position");
        for p = 1:numel(ports.Outport)
            if get_param(ports.Outport(p), "Line") == -1
                terminator = add_block("simulink/Sinks/Terminator", ...
                    meters{k} + " end " + p, MakeNameUnique="on", ...
                    Position=[position(3) + 15, position(2) + 20*p, position(3) + 30, position(2) + 20*p + 15]);
                terminatorPorts = get_param(terminator, "PortHandles");
                add_line(model, ports.Outport(p), terminatorPorts.Inport(1));
            end
        end
    end
end

function names = neighbours(block, maskType)
% neighbours  Blocks of one mask type wired directly to a block.
    names = {};
    connectivity = get_param(block, "PortConnectivity");
    for k = 1:numel(connectivity)
        for other = [reshape(connectivity(k).DstBlock, 1, []), reshape(connectivity(k).SrcBlock, 1, [])]
            if other > 0 && get_param(other, "MaskType") == maskType
                names{end+1} = getfullname(other); %#ok<AGROW>
            end
        end
    end
end

function bus = busesOnBlock(block)
% busesOnBlock  Bus number of the "Bus N" measurement wired to a block.
    bus = busFromNames(neighbours(block, "Three-Phase VI Measurement"));
end

function bus = busOnSide(block, portType)
% busOnSide  Bus number of the "Bus N" measurement wired to one port of a block.
    connectivity = get_param(block, "PortConnectivity");
    entry = connectivity(string({connectivity.Type}) == portType);
    names = {};
    for other = [reshape(entry.DstBlock, 1, []), reshape(entry.SrcBlock, 1, [])]
        if other > 0 && get_param(other, "MaskType") == "Three-Phase VI Measurement"
            names{end+1} = getfullname(other); %#ok<AGROW>
        end
    end
    bus = busFromNames(names);
end

function bus = busFromNames(names)
    numbers = [];
    for k = 1:numel(names)
        token = regexp(names{k}, "/Bus (\d+)\s*$", "tokens", "once");
        if ~isempty(token)
            numbers(end+1) = str2double(token{1}); %#ok<AGROW>
        end
    end
    numbers = unique(numbers);
    if numel(numbers) ~= 1
        error("buildFaultModel14:busNotFound", "Expected one bus measurement, found %s.", mat2str(numbers));
    end
    bus = numbers;
end

function value = evalNumber(expression)
% evalNumber  Evaluate a numeric block-parameter expression such as 0.04/(2*pi*50).
    value = eval(char(expression));
end
