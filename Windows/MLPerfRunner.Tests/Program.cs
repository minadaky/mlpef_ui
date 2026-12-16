using MLPerfRunner;
using System.IO;

const string fixture = """
    {"Model Name":"Qwen 3 8B","Scenario Name":"qwen3","Benchmark Success":true,
    "overall_results":{"Geomean 2nd+ Token Generation Rate":42},"category_results":{}}
    """;
const string winMlFailure = "WindowsML EP initialization failed: Catalog EP acquisition failed: " +
    "Failed to ensure provider ready. (extended error=0x80073D3B)";

if (args.Contains("--hold-pipes"))
{
    File.WriteAllText(args[1], System.Diagnostics.Process.GetCurrentProcess().Id.ToString());
    await Task.Delay(TimeSpan.FromMinutes(2));
    return;
}

if (args.Contains("--config"))
{
    string Arg(string label) => args[Array.IndexOf(args, label) + 1];
    if (args.Contains("--enumerate-devices"))
    {
        if (File.Exists(Path.Combine(Environment.CurrentDirectory, "winml-failure")))
            Console.Error.WriteLine("ERROR: " + winMlFailure);
        else
        {
            Console.WriteLine("Device ID: 0, Device Name: Unknown (not supported: wrong adapter)");
            Console.WriteLine("Device ID: 1, Device Name: NVIDIA RTX 5090");
        }
    }
    else
    {
        if (Arg("--config").IndexOf("_Diffusers-", StringComparison.Ordinal) >= 0 && args.Contains("--device-id"))
            throw new InvalidOperationException("Diffusers does not accept --device-id.");
        if (File.Exists(Path.Combine(Environment.CurrentDirectory, "hold-pipes")))
        {
            var marker = Path.Combine(Arg("--output-dir"), "descendant-pid");
            var info = new System.Diagnostics.ProcessStartInfo(
                System.Reflection.Assembly.GetExecutingAssembly().Location, $"--hold-pipes \"{marker}\"") { UseShellExecute = false };
            using var child = System.Diagnostics.Process.Start(info);
            for (int attempt = 0; attempt < 200 && !File.Exists(marker); attempt++) await Task.Delay(20);
            if (!File.Exists(marker)) throw new InvalidOperationException("Test child did not start.");
        }
        if (File.Exists(Path.Combine(Environment.CurrentDirectory, "sleep")))
        {
            File.WriteAllText(Path.Combine(Arg("--output-dir"), "started"), "");
            await Task.Delay(TimeSpan.FromMinutes(2));
        }
        bool success = !File.Exists(Path.Combine(Environment.CurrentDirectory, "fail"));
        string failedFixture = fixture.Replace("\"Benchmark Success\":true", "\"Benchmark Success\":false");
        string output = success ? fixture : failedFixture;
        if (File.Exists(Path.Combine(Environment.CurrentDirectory, "multiple-results")))
        {
            string WithDevice(string json, string device) =>
                json.Replace("\n", "").Replace("\"category_results\":{}",
                    $"\"category_results\":{{}},\"EP Configuration\":{{\"device_name\":\"{device}\"}}");
            output = WithDevice(fixture, "First device") + Environment.NewLine + WithDevice(output, "Second device");
        }
        File.WriteAllText(Path.Combine(Arg("--output-dir"), "results.json"), output);
        File.WriteAllText(Path.Combine(Arg("--output-dir"), "selected-device"),
            args.Contains("--device-id") ? Arg("--device-id") : "config default");
    }
    return;
}

static void Require(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}

var samplingTiles = UtilizationTile.From(null);
Require(samplingTiles.Length == 5 && samplingTiles.All(tile => !tile.HasValue && tile.Detail == "Sampling..."),
    "The utilization panel must contain five compact meters and distinguish initial sampling.");
const ulong gib = 1024UL * 1024 * 1024;
var hostSample = new HostSample(.32, 3 * gib, 16 * gib, 0, null, .77, "AC power");
var meters = UtilizationTile.From(hostSample);
Require(meters[1].Title == "RAM used" && meters[1].Fraction == .8125 &&
    meters[1].Detail.EndsWith(" GiB available") && meters[1].AccessibleName.Contains(meters[1].Reading),
    "RAM must show the complement of available memory, with available GiB beneath the dial.");
Require(meters[2].HasValue && meters[2].Fraction == 0 && meters[2].ArcPath is null &&
    !meters[3].HasValue && meters[3].Detail == "Unavailable" && meters[3].Reading == "\u2014",
    "A measured idle GPU must remain distinct from an unavailable NPU.");
Require(meters[4] is { Title: "Battery", Fraction: .77, IsAcPower: true, IsPower: false } &&
    meters[4].AccessibleName.Contains("AC power") && meters[4].AccessibleName.Contains(meters[4].Reading),
    "AC power must not hide battery charge, including from accessibility.");
var desktopPower = UtilizationTile.From(hostSample with { Battery = null })[4];
Require(desktopPower is { Title: "Power", IsPower: true, HasValue: false, HasPowerSource: true, IsAcPower: true },
    "A desktop must show a power icon and source badge without inventing a battery percentage.");
var batteryPower = UtilizationTile.From(hostSample with { Battery = 0, PowerSource = "On battery" })[4];
Require(batteryPower is { Title: "Battery", Fraction: 0, IsAcPower: false, HasPowerSource: true, IsPower: false },
    "An empty battery must still show a measured battery dial and battery-source badge.");
var invalidMeters = UtilizationTile.From(hostSample with
{
    TotalMemory = 0, Cpu = double.NaN, Gpu = double.PositiveInfinity, Battery = null, PowerSource = null
});
Require(invalidMeters.All(tile => !tile.HasValue) && !invalidMeters[4].HasPowerSource &&
    invalidMeters[4].Detail == "Unavailable",
    "Invalid memory totals, nonfinite counters, and missing power data must remain unavailable.");
Require(!UtilizationTile.From(hostSample with { AvailableMemory = 17 * gib })[1].HasValue,
    "Available memory greater than total must not generate a misleading used percentage.");
var previousCulture = System.Globalization.CultureInfo.CurrentCulture;
try
{
    System.Globalization.CultureInfo.CurrentCulture = System.Globalization.CultureInfo.GetCultureInfo("fr-FR");
    var dial = UtilizationTile.From(hostSample with { Cpu = 1.1 })[0];
    Require(dial.Fraction == 1 && dial.ArcPath is not null && dial.ArcPath.Split('A').Length == 3,
        "A full dial must remain drawable when a counter exceeds 100%.");
    Require(UtilizationTile.From(hostSample)[0].ArcPath?.Contains(".") == true,
        "Dial geometry must retain invariant decimal separators in a comma-decimal locale.");
}
finally { System.Globalization.CultureInfo.CurrentCulture = previousCulture; }

Exception? footerFailure = null;
string uiStorage = Path.Combine(Path.GetTempPath(), "mlperf-ui-test-" + Guid.NewGuid().ToString("N"));
var footerThread = new Thread(() =>
{
    try
    {
        var app = new App();
        app.InitializeComponent();
        var window = new MainWindow(uiStorage);
        Require(!window.HistoryPanel.IsExpanded && !window.AdvancedPanel.IsExpanded,
            "Run history and Advanced must both start collapsed on first launch.");
        var template = (System.Windows.DataTemplate)window.FindResource("UtilizationTile");
        var tile = (System.Windows.Controls.Border)template.LoadContent();
        tile.DataContext = UtilizationTile.From(hostSample with { Cpu = 1 })[0];
        tile.Measure(new System.Windows.Size(176, 70));
        tile.Arrange(new System.Windows.Rect(0, 0, 176, 70));
        tile.UpdateLayout();
        var dial = (System.Windows.Controls.Grid)((System.Windows.Controls.Grid)tile.Child).Children[0];
        var track = (System.Windows.Shapes.Ellipse)dial.Children[0];
        var arc = (System.Windows.Shapes.Path)dial.Children[1];
        var trackBounds = track.RenderedGeometry.Bounds;
        var trackOrigin = track.TranslatePoint(new System.Windows.Point(), dial);
        trackBounds.Offset(trackOrigin.X, trackOrigin.Y);
        var arcBounds = arc.Data.Bounds;
        var arcOrigin = arc.TranslatePoint(new System.Windows.Point(), dial);
        arcBounds.Offset(arcOrigin.X, arcOrigin.Y);
        Require(Math.Abs(trackBounds.Left - arcBounds.Left) < .01 && Math.Abs(trackBounds.Top - arcBounds.Top) < .01 &&
            Math.Abs(trackBounds.Width - arcBounds.Width) < .01 && Math.Abs(trackBounds.Height - arcBounds.Height) < .01,
            "The utilization track and progress arc must share the same centerline bounds.");
        const System.Reflection.BindingFlags flags = System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic;
        void Set(string name, object? value) => typeof(MainWindow).GetField(name, flags)!.SetValue(window, value);
        void Refresh() => typeof(MainWindow).GetMethod("RefreshControls", flags)!.Invoke(window, null);
        Require(window.FindName("SetupCard") is null, "Runtime setup must not add a missing-client card to the page.");
        Set("runtime", Path.Combine(Path.GetTempPath(), "mlperf-footer-test-" + Guid.NewGuid().ToString("N")));
        Set("runtimeError", "MLPerf Client is not installed.");
        Set("canInstallHere", true);
        Refresh();
        Require(window.StatusText.Text == "MLPerf Client unavailable" &&
            window.StatusDetail.Text == "MLPerf Client is not installed." &&
            window.SetupButton.Visibility == System.Windows.Visibility.Visible &&
            (string)window.SetupButton.Content == "Retry",
            "A missing shared runtime must expose its status and retry action in the footer.");
        using var cancellation = new CancellationTokenSource();
        Set("operation", cancellation);
        Set("installing", true);
        Set("installationMessage", "Downloading the official MLPerf Client...");
        Set("installationFraction", .4);
        Refresh();
        Require(window.StatusText.Text == "Setting up MLPerf Client" &&
            window.StatusDetail.Text == "Downloading the official MLPerf Client..." &&
            window.Progress.Visibility == System.Windows.Visibility.Visible && window.Progress.Value == .4 &&
            window.SetupButton.Visibility == System.Windows.Visibility.Collapsed &&
            (string)window.StopButton.Content == "Cancel" && window.StopButton.IsEnabled,
            "Automatic setup must show download progress and Cancel only in the footer.");
        cancellation.Cancel();
        Refresh();
        Require(window.StatusText.Text == "Cancelling download..." && !window.StopButton.IsEnabled,
            "Cancellation must remain visible and cannot be requested twice.");
        Set("operation", null);
        Set("installing", false);
        Set("installationMessage", "Installation cancelled. Retry when ready.");
        Refresh();
        Require(window.StatusDetail.Text.Contains("cancelled") &&
            window.SetupButton.Visibility == System.Windows.Visibility.Visible &&
            window.Progress.Visibility == System.Windows.Visibility.Collapsed &&
            window.ProgressPulse.Visibility == System.Windows.Visibility.Collapsed,
            "Cancelled setup must offer Retry and remove active progress.");
        Set("installationError", "Release archive SHA-256 does not match the pinned digest.");
        Refresh();
        Require(window.StatusText.Text == "MLPerf Client installation failed" && window.StatusDetail.Text.Contains("SHA-256"),
            "Installation failures must retain their diagnostic in the footer rather than show Ready.");
        Set("canInstallHere", false);
        Refresh();
        Require((string)window.SetupButton.Content == "Reload",
            "Custom or existing runtimes must offer Reload rather than an unsafe overwrite.");
        Set("installationError", null);
        Set("installationMessage", null);
        Set("runtimeError", null);
        Refresh();
        Require(window.SetupButton.Visibility == System.Windows.Visibility.Collapsed && window.StatusDetail.Text.Length == 0,
            "A ready runtime must not retain setup actions or stale errors.");
        window.HistoryPanel.IsExpanded = true;
        window.Close();
        var reopened = new MainWindow(uiStorage);
        Require(reopened.HistoryPanel.IsExpanded && !reopened.AdvancedPanel.IsExpanded,
            "The next launch must restore Run history and Advanced independently.");
        reopened.HistoryPanel.IsExpanded = false;
        reopened.AdvancedPanel.IsExpanded = true;
        reopened.Close();
        var reopenedAgain = new MainWindow(uiStorage);
        Require(!reopenedAgain.HistoryPanel.IsExpanded && reopenedAgain.AdvancedPanel.IsExpanded,
            "Subsequent launches must retain the user's latest expanded and collapsed choices.");
        reopenedAgain.Close();
        File.WriteAllText(Path.Combine(uiStorage, "ui-state.json"), "{\"HistoryExpanded\":\"invalid\",\"AdvancedExpanded\":false}");
        bool rejected = false;
        try { DisclosureState.Load(Path.Combine(uiStorage, "ui-state.json")); }
        catch (InvalidDataException) { rejected = true; }
        Require(rejected, "Invalid stored preferences must be reported rather than silently accepted.");
        app.Shutdown();
    }
    catch (Exception ex) { footerFailure = ex; }
});
footerThread.SetApartmentState(ApartmentState.STA);
footerThread.Start();
footerThread.Join();
if (Directory.Exists(uiStorage)) Directory.Delete(uiStorage, recursive: true);
if (footerFailure is not null) throw new InvalidOperationException("Footer setup regression failed.", footerFailure);

var adapters = Graphics.HighPerformanceFirst();
Console.WriteLine("DXGI: " + string.Join(", ", adapters.Select(adapter => adapter.Name)));
var manifest = RuntimeManifest.Load();
var progress = new Progress<InstallProgress>(update =>
{
    if (update.Fraction is null or 1) Console.WriteLine(update.Message);
});
if (args.Length is 2 or 3 && args[0] == "--install")
{
    string platform = args.Length == 3 ? args[2] : RuntimeManifest.Platform;
    await new RuntimeInstaller(manifest, platform).InstallAsync(args[1], progress, CancellationToken.None);
    args = ["--catalog", args[1], platform];
}
if (args.Length == 3 && args[0] == "--catalog")
{
    string platform = args[2];
    var official = Config.Load(args[1], platform, manifest);
    var winml = Suites.Candidates(official, BenchmarkPath.WindowsML).ToArray();
    var ihv = Suites.Candidates(official, BenchmarkPath.Ihv).ToArray();
    Require(winml.Select(config => config.Group).Distinct().Count() == 4, "Expected four workloads in the official WindowsML catalog.");
    Require(ihv.Select(config => config.Group).Distinct().Count() == 4, "Expected four workloads in the official IHV catalog.");
    Require(winml.All(config => config.Provider == "WindowsML") && !ihv.Any(config => config.Provider == "WindowsML"),
        "Official suite providers must be disjoint.");
    Console.WriteLine($"{platform}: {official.Count} catalog entries, {winml.Length} WindowsML candidates, {ihv.Length} IHV candidates");
    return;
}

static Config Candidate(string id, string model, string provider, string type, bool packaged = true) =>
    new(id, id, model, provider, type, packaged);
var cuda = Candidate("llm/qwen3/NVIDIA_llamacpp-CUDA_GPU.json", "Qwen 3 8B", "llama-cpp", "GPU");
var win = Candidate("llm/qwen3/NVIDIA_WindowsML-NvTensorRtRtx_GPU.json", "Qwen 3 8B", "WindowsML", "GPU");
var npu = Candidate("llm/qwen3/Qualcomm_NativeQNN_NPU.json", "Qwen 3 8B", "NativeQNN", "NPU");
var phi = cuda with { Id = "llm/phi4mini/NVIDIA_llamacpp-CUDA_GPU.json", Model = "Phi 4 Mini" };
Config[] catalog = [cuda, win, npu, phi,
    cuda with { Id = "llm/experimental/qwen3/NVIDIA_llamacpp-CUDA_GPU.json" },
    cuda with { Id = "llm/qwen3/NVIDIA_llamacpp-CUDA_other_GPU.json", Packaged = false },
    cuda with { Id = "llm/qwen3/macOS_llamacpp-Metal_GPU.json" }];
Require(Suites.Candidates(catalog, BenchmarkPath.WindowsML).SequenceEqual([win]), "Base must use packaged WindowsML only.");
var ihvCandidates = Suites.Candidates(catalog, BenchmarkPath.Ihv).ToArray();
Require(ihvCandidates.Length == 3 && !ihvCandidates.Contains(win), "IHV suite must exclude WinML and nonstandard configs.");
var supported = Probe.Parse("\tDevice ID: 0, Device Name: Adapter (not supported: driver)\r\n" +
    "\tDevice ID: 1, Device Name: NVIDIA RTX 5090\r\n", 0);
Require(supported.Devices.SequenceEqual([new Device(1, "NVIDIA RTX 5090")]), "Probe picked an unsupported adapter.");
Require(Probe.Parse("No benchmark results to display.", 0).State == ProbeState.Inconclusive, "No devices is not a successful probe.");
Require(Probe.Parse("Device ID: 1, Device Name: adapter", 1).State == ProbeState.Inconclusive, "Nonzero exit cannot verify support.");
Require(Probe.Parse("ERROR: " + winMlFailure, 0) is { State: ProbeState.Inconclusive, Diagnostic: winMlFailure },
    "A catalog acquisition error must remain visible when the CLI exits successfully.");
var probes = new Dictionary<string, Probe>
{
    [cuda.Id] = supported, [phi.Id] = supported, [npu.Id] = new(ProbeState.Supported, [new Device(0, "Qualcomm NPU")])
};
GraphicsAdapter[] detected = [new("NVIDIA RTX 5090", 0x10de, 32UL << 30)];
var ranked = Suites.Select(ihvCandidates, probes, detected);
Require(ranked.Select(selection => selection.Config).SequenceEqual([phi, cuda]), "Rank a supported discrete GPU above NPU per workload.");
var hardware = new[] { new Silicon("NVIDIA", "GPU", "NVIDIA RTX 5090"), new Silicon("Qualcomm", "NPU", "Hexagon NPU") };
Require(Suites.Preview(ihvCandidates, hardware, detected).Last().Config == cuda,
    "The hardware preview must use the same GPU preference as the verified suite.");
Silicon[] gpuOnly = [new("NVIDIA", "GPU", "NVIDIA RTX 5090"), new("AMD", "CPU", "AMD Ryzen")];
Require(cuda.MatchesHost(gpuOnly) && !npu.MatchesHost(gpuOnly),
    "The matching catalog must keep GPU configs and exclude Native QNN on a machine without an NPU.");
Require(!npu.MatchesHost([.. gpuOnly, new("NVIDIA", "NPU", "NVIDIA NPU")]) && npu.MatchesHost(hardware),
    "An NPU from another vendor must not make a Qualcomm config match.");
Require(!npu.MatchesHost(hardware, new(ProbeState.Unsupported, [])) &&
    npu.MatchesHost(gpuOnly, new(ProbeState.Supported, [new Device(0, "Hexagon NPU")])),
    "Successful and unsupported client probes must override inventory hints.");
var amdHybrid = Candidate("llm/qwen3/AMD_OrtGenAI-RyzenAI_NPU-GPU.json", "Qwen 3 8B", "OrtGenAI-RyzenAI", "NPU and GPU");
var amdNpu = new Silicon("AMD", "NPU", "AMD NPU");
Require(!amdHybrid.MatchesHost([.. gpuOnly, amdNpu]) &&
    amdHybrid.MatchesHost([amdNpu, new("AMD", "GPU", "AMD Radeon")]),
    "A hybrid config requires both accelerators for its supported vendor.");
Require(Suites.Preview([npu], [new Silicon("Qualcomm", "CPU", "Snapdragon CPU")], []).Count == 0,
    "A CPU vendor alone must not make an NPU appear available.");
Require(Suites.Preview([npu with { DeviceType = "NPU_CPU" }], hardware, detected).Count == 0,
    "A hybrid preview requires both kinds of silicon.");
var intelHybrid = Candidate("llm/qwen3/Intel_NativeOpenVINO_NPU.json", "Qwen 3 8B", "NativeOpenVINO", "NPU_CPU");
Silicon[] mixed = [new("AMD", "CPU", "AMD Ryzen"), new("Intel", "NPU", "Intel AI Boost")];
var hybridPreview = Suites.Preview([intelHybrid], mixed, []).Single();
Require(Suites.RunSilicon(hybridPreview, mixed).SequenceEqual([mixed[1], mixed[0]]),
    "An Intel hybrid config must display the actual AMD CPU next to its Intel NPU.");
var verifiedHybrid = new Selection(intelHybrid, new Device(0, "Intel AI Boost"));
Require(Suites.RunSilicon(verifiedHybrid, mixed).Last() == mixed[0],
    "A provider device name must not override the vendor of the system CPU.");
Silicon[] mixedGpu = [new("AMD", "GPU", "AMD Radeon RX 9070"), new("Intel", "GPU", "Intel Arc B580")];
var intelConfig = intelHybrid with { DeviceType = "GPU" };
Require(Suites.RunSilicon(new(intelConfig, new(0, "AMD Radeon RX 9070")), mixedGpu).Single() == mixedGpu[0],
    "A verified device must use the detected adapter vendor, not the config vendor.");
Require(Suites.RunSilicon(new(intelConfig, new(0, "Generic GPU")), mixedGpu).Single().Vendor == "",
    "A generic device name must not be used to guess the brand on a mixed-GPU machine.");
probes[cuda.Id] = new(ProbeState.Unsupported, []);
Require(Suites.Select(ihvCandidates, probes, detected).Last().Config == npu, "Fall back to verified NPU when the GPU is unsupported.");
Require(Suites.Select([win], probes, detected).Count == 0, "Unsupported WinML cannot fall back to an IHV config.");
var fp8 = Candidate("image-gen/flux2klein/NVIDIA_Diffusers-CUDA_GPU_FP8.json", "FLUX.2 Klein 4B", "Diffusers", "GPU");
var fp4 = fp8 with { Id = fp8.Id.Replace("FP8", "NVFP4") };
probes[fp8.Id] = probes[fp4.Id] = supported;
Require(Suites.Select([fp8, fp4], probes, detected).Single().Config == fp4, "Prefer verified NVFP4 on a recognized Blackwell GPU.");
Require(Suites.Select([fp8, fp4], probes, [new("NVIDIA RTX 4090", 0x10de, 24UL << 30)]).Single().Config == fp8,
    "Do not prefer NVFP4 on an unrecognized GPU.");
var command = Suites.Command(@"C:\MLPerf Runner", cuda, @"C:\Shared Cache", @"C:\Output", false, 1);
Require(command.Arguments.Contains("\"base\"") && command.Arguments.Contains("\"C:\\Shared Cache\"") &&
    command.Arguments.EndsWith("\"--device-id\" \"1\""), "Benchmark arguments must preserve paths and pin the selected device.");
Require(new[] { fp8, npu, amdHybrid }.All(config =>
    !Suites.Command(@"C:\MLPerf Runner", config, @"C:\Shared Cache", @"C:\Output", false, 1).Arguments.Contains("--device-id")),
    "Do not pass --device-id to providers whose preparation stage rejects the override.");

Require(Results.Metrics(Json.Read(fixture), false).Single() == new ResultMetric("Geomean 2nd+ Token Generation Rate", "42 tokens/s"),
    "Show original metric and unit.");
var agentic = Json.Read("""
    {"overall_results":null,"category_results":{"SWE Agent":{"Avg Expected Duration":12,"Is Agentic":true}}}
    """);
Require(Results.Metrics(agentic, false).Count == 0 &&
    Results.Categories(agentic).Single() is { Name: "SWE Agent", IsAgentic: true } category &&
    category.Metrics.Single() == new ResultMetric("Avg Expected Duration", "12 s"),
    "An agentic result without an overall score must expose its original category metrics.");

var testPath = Path.Combine(Path.GetTempPath(), "MLPerf Runner tests " + Guid.NewGuid().ToString("N"));
var fake = Path.Combine(testPath, "runtime");
Directory.CreateDirectory(fake);
try
{
    var configFile = Path.Combine(fake, "example.json");
    File.WriteAllText(configFile, """
        {"SystemConfig":{},"Scenarios":[{"Name":"flux2klein","ExecutionProviders":[
        {"Name":"Diffusers","Config":{"device_type":"GPU","backend":"CUDA","optimizations":[{"type":"tensorrt_rtx"}]}}]}]}
        """);
    var imageConfig = Config.Read(fp8.Id, configFile, true);
    Require(imageConfig.SiliconType == "GPU" && imageConfig.ApiTitle == "Diffusers / CUDA / TensorRT RTX",
        "Show the complete API stack from the official config metadata.");
    Require((win with { Backend = "NvTensorRtRtx" }).ApiTitle == "WinML / TensorRT RTX",
        "The WindowsML card must identify the WinML execution provider.");
    string invalidRuntime = Path.Combine(testPath, "invalid-runtime");
    Directory.CreateDirectory(invalidRuntime);
    File.WriteAllText(Path.Combine(invalidRuntime, "mlperf-windows.exe"), "");
    File.WriteAllText(Path.Combine(invalidRuntime, "installation.json"), Json.Write(new
    {
        version = manifest.Version, platform = RuntimeManifest.Platform, catalogRevision = manifest.CatalogRevision,
        packagedConfigs = new object[] { 42 }
    }));
    try
    {
        Config.Load(invalidRuntime, RuntimeManifest.Platform, manifest);
        throw new InvalidOperationException("Invalid installation metadata was accepted.");
    }
    catch (InvalidDataException ex)
    {
        Require(ex.Message.Contains("packagedConfigs"), "A malformed catalog manifest must report the invalid field.");
    }

    var frontend = typeof(Config).Assembly.Location;
    File.Copy(frontend, Path.Combine(fake, Path.GetFileName(frontend)));
    File.Copy(System.Reflection.Assembly.GetExecutingAssembly().Location, Path.Combine(fake, "mlperf-windows.exe"));
    var engine = new RunEngine(fake, testPath, new Activity());
    var individual = await engine.RunAsync("Advanced config test", [cuda], detected, false, false, CancellationToken.None);
    Require(individual.Record.Status == "Completed" && individual.Record.Configs.SequenceEqual([cuda.Id]) &&
        !Directory.Exists(Path.Combine(individual.Directory, "probe-1")) &&
        File.ReadAllText(Path.Combine(individual.Directory, "config-1", "selected-device")) == "config default",
        "Running an Advanced config must execute just that config, using its original device settings.");

    string multiple = Path.Combine(fake, "multiple-results");
    File.WriteAllText(multiple, "");
    var multi = await engine.RunAsync("Multiple devices test", [cuda], detected, false, false, CancellationToken.None);
    Require(multi.Record.Status == "Completed" && Results.Open(Path.Combine(multi.Directory, "config-1")).Length == 2,
        "Multiple valid MLPerf result records from one config must not fail the run.");
    File.Delete(multiple);

    var observed = new ProbeObserver();
    var complete = await engine.RunAsync("IHV test", [cuda, phi], detected, false, true, CancellationToken.None,
        observed, [cuda.Group, phi.Group, fp8.Group]);
    Require(observed.Latest?.Count == 2 && observed.Latest.Values.All(result => result.State == ProbeState.Supported),
        "The UI must receive verified devices after probing.");
    Require(complete.Record.Status == "Completed with unavailable workloads" && complete.Record.Skipped.Length == 2,
        complete.Record.Error ?? "Partial suite coverage must be explicit.");
    Require(complete.Record.Skipped.Any(reason => reason.StartsWith(fp8.Group) && reason.Contains("no matching device")) &&
        complete.Record.Skipped.Any(reason => reason.StartsWith("Agentic") && reason.Contains("not packaged")),
        "Distinguish a hardware-filtered workload from one the release does not package.");
    Require(File.ReadAllText(Path.Combine(complete.Directory, "config-2", "selected-device")) == "1",
        "The verified device ID must reach the CLI.");
    var persisted = RunRecord.Load(complete.Directory);
    Require(persisted.Configs.SequenceEqual([phi.Id, cuda.Id]) &&
        persisted.Devices?.All(device => device.EndsWith("(CLI device 1)")) == true,
        "Run results must persist in execution order with the chosen silicon.");

    var diffusers = await engine.RunAsync("Diffusers test", [fp8], detected, false, true, CancellationToken.None);
    Require(diffusers.Record.Status == "Completed with unavailable workloads" &&
        diffusers.Record.Devices?.Single() == "Provider-selected device",
        diffusers.Record.Error ?? "Diffusers must keep its own device settings after successful enumeration.");

    string failureMarker = Path.Combine(fake, "winml-failure");
    File.WriteAllText(failureMarker, "");
    var winml = await engine.RunAsync("Platform test", [win], detected, false, true, CancellationToken.None);
    Require(winml.Record.Status == "Failed" && winml.Record.Error?.Contains(winMlFailure) == true &&
        !Directory.Exists(Path.Combine(winml.Directory, "config-1")),
        "A failed WinML catalog acquisition must stop inference and retain the underlying error.");
    File.Delete(failureMarker);

    string pipes = Path.Combine(fake, "hold-pipes");
    File.WriteAllText(pipes, "");
    using (var deadline = new CancellationTokenSource(TimeSpan.FromSeconds(10)))
    {
        var drained = await engine.RunAsync("Inherited pipes test", [cuda], detected, false, false, deadline.Token);
        Require(drained.Record.Status == "Completed" &&
            File.Exists(Path.Combine(drained.Directory, "config-1", "descendant-pid")),
            "An exited CLI must not leave the run waiting on a descendant holding its pipes.");
    }
    File.Delete(pipes);

    string fail = Path.Combine(fake, "fail");
    File.WriteAllText(fail, "");
    File.WriteAllText(multiple, "");
    var failed = await engine.RunAsync("IHV test", [cuda, phi], detected, false, true, CancellationToken.None);
    Require(failed.Record.Status == "Failed" && !Directory.Exists(Path.Combine(failed.Directory, "config-2")),
        "A benchmark result with success=false must stop the queue, even when the process exits zero.");
    File.Delete(fail);
    File.Delete(multiple);

    File.WriteAllText(Path.Combine(fake, "sleep"), "");
    using var cancellation = new CancellationTokenSource(TimeSpan.FromSeconds(15));
    var pending = engine.RunAsync("Cancellation test", [cuda], detected, false, true, cancellation.Token);
    while (!Directory.EnumerateFiles(testPath, "started", SearchOption.AllDirectories).Any())
        await Task.Delay(50, cancellation.Token);
    cancellation.Cancel();
    Require(await Task.WhenAny(pending, Task.Delay(5000)) == pending, "Cancellation did not terminate the process.");
    var cancelled = await pending;
    Require(cancelled.Record.Status == "Cancelled", "Cancelling a running process must persist a cancelled state.");
}
finally { Directory.Delete(testPath, recursive: true); }
Console.WriteLine("Windows benchmark tests passed.");

sealed class ProbeObserver : IProgress<IReadOnlyDictionary<string, Probe>>
{
    public IReadOnlyDictionary<string, Probe>? Latest { get; private set; }
    public void Report(IReadOnlyDictionary<string, Probe> value) => Latest = value;
}
