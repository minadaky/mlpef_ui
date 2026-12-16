using System.Diagnostics;
using System.Text.RegularExpressions;

namespace MLPerfRunner;

public enum BenchmarkPath { WindowsML, Ihv }

public sealed record Config(string Id, string Title, string Model, string Provider, string DeviceType, bool Packaged,
    string? Backend = null, bool UsesTensorRt = false)
{
    public string Workload => Id.Split('/')[0] switch
    {
        "agentic" => "Agentic", "image-gen" => "Image generation", "vlm" => "Vision + language", _ => "Language"
    };
    public string Category => Id.Contains("/experimental/") ? "Experimental"
        : Id.Contains("/extended/") ? "Extended" : "Standard";
    public string Group => $"{Workload} / {Model}";
    public bool IsWindows => Vendor is "AMD" or "Intel" or "NVIDIA" or "Qualcomm"
        && (Provider is "WindowsML" or "NativeOpenVINO" or "NativeQNN" or "Diffusers" or
            "OrtGenAI-AMDGPU" or "OrtGenAI-RyzenAI" || Provider == "llama-cpp" && Id.Contains("-CUDA_"));
    public string Vendor => Path.GetFileName(Id).Split('_')[0];
    // MLPerf Client 2.5 accepts --device-id for only these execution providers.
    public bool CanOverrideDevice => Provider is "WindowsML" or "NativeOpenVINO" or "llama-cpp";
    public string SiliconType => string.Join(" + ", SiliconKinds);
    public IReadOnlyList<string> SiliconKinds => DeviceType switch
    {
        "NPU and GPU" => ["NPU", "GPU"],
        "NPU_CPU" => ["NPU", "CPU"],
        "CPU" or "GPU" or "NPU" => [DeviceType],
        _ => []
    };

    public string ApiTitle => Provider switch
    {
        "WindowsML" => Backend is { Length: > 0 } ? $"WinML / {BackendTitle(Backend)}" : "WinML",
        "NativeOpenVINO" => "OpenVINO",
        "NativeQNN" => "QNN",
        "OrtGenAI-AMDGPU" => "ONNX Runtime GenAI / HIP",
        "OrtGenAI-RyzenAI" => "ONNX Runtime GenAI / Ryzen AI",
        "llama-cpp" when Backend is { Length: > 0 } => $"llama.cpp / {BackendTitle(Backend)}",
        "llama-cpp" => "llama.cpp",
        "Diffusers" when Backend is { Length: > 0 } => $"Diffusers / {BackendTitle(Backend)}" +
            (UsesTensorRt ? " / TensorRT RTX" : ""),
        _ => Provider
    };

    private static string BackendTitle(string backend) => backend switch
    {
        "NvTensorRtRtx" or "NvTensorRTRTXExecutionProvider" => "TensorRT RTX",
        "AMDGPUExecutionProvider" => "HIP",
        "RyzenAI" or "RYZENAI" => "Ryzen AI",
        _ => backend
    };

    public uint VendorId => Vendor switch
    {
        "NVIDIA" => 0x10de, "Intel" => 0x8086, "AMD" => 0x1002, "Qualcomm" => 0x5143, _ => 0
    };

    public bool InSuite(BenchmarkPath path) => Packaged && IsWindows && Category == "Standard"
        && (path == BenchmarkPath.WindowsML ? Provider == "WindowsML" : Provider != "WindowsML");

    internal bool IsMatchingChip(Silicon chip, string kind) =>
        chip.Kind == kind && (kind == "CPU" || chip.Vendor == Vendor);

    public bool HasDetectedSilicon(IReadOnlyList<Silicon> installed)
    {
        var kinds = SiliconKinds;
        return kinds.Count > 0 && kinds.All(kind => installed.Any(chip => IsMatchingChip(chip, kind)));
    }

    public bool MatchesHost(IReadOnlyList<Silicon> installed, Probe? probe = null) =>
        Packaged && IsWindows && (probe?.State switch
        {
            ProbeState.Supported => true,
            ProbeState.Unsupported => false,
            _ => HasDetectedSilicon(installed)
        });

    public static Config Read(string id, string file, bool packaged)
    {
        var root = Json.Read(File.ReadAllText(file));
        var scenarios = root.Required<object[]>("Scenarios");
        if (scenarios.Length == 0) throw new InvalidDataException($"No scenarios in {id}.");
        var scenario = Json.Object(scenarios[0]);
        var providers = scenario.Required<object[]>("ExecutionProviders");
        if (providers.Length == 0) throw new InvalidDataException($"No execution providers in {id}.");
        var ep = Json.Object(providers[0]);
        string model = scenario.Text("Name");
        model = model.ToLowerInvariant() switch
        {
            "qwen3" => "Qwen 3 8B", "phi4mini" => "Phi 4 Mini", "flux2klein" => "FLUX.2 Klein 4B",
            "llama3" or "llama3.1" => "Llama 3.1 8B", _ => model
        };
        var system = root.Required<Dictionary<string, object>>("SystemConfig");
        string? title = system.OptionalText("Comment");
        var name = ep.Text("Name");
        var options = ep.TryGetValue("Config", out var value) ? value as Dictionary<string, object> : null;
        var type = options?.OptionalText("device_type") ?? "";
        var backend = options?.OptionalText("device_ep") ?? options?.OptionalText("backend");
        bool usesTensorRt = options is not null && options.TryGetValue("optimizations", out var optimizations) &&
            optimizations is object[] entries && entries.OfType<Dictionary<string, object>>().Any(item =>
                item.OptionalText("type") == "tensorrt_rtx");
        // Multi-provider/scenario files can be browsed but are not part of the one-result-per-config flow.
        if (scenarios.Length != 1 || providers.Length != 1) packaged = false;
        return new(id, title ?? id, model, name, type, packaged, backend, usesTensorRt);
    }

    public static List<Config> Load(string root, string platform, RuntimeManifest manifest)
    {
        var installation = Json.Read(File.ReadAllText(Path.Combine(root, "installation.json")));
        if (installation.Text("version") != manifest.Version || installation.Text("platform") != platform ||
            installation.Text("catalogRevision") != manifest.CatalogRevision ||
            !File.Exists(Path.Combine(root, "mlperf-windows.exe")))
            throw new InvalidDataException($"Expected an MLPerf Client {manifest.Version} {platform} installation.");

        var catalogRoot = Path.Combine(root, "catalog");
        var packaged = new HashSet<string>(installation.TextArray("packagedConfigs")
            .Select(value => value.Replace('\\', '/')), StringComparer.OrdinalIgnoreCase);
        var configs = Directory.EnumerateFiles(catalogRoot, "*.json", SearchOption.AllDirectories)
            .Select(file => (File: file, Id: Platform.RelativePath(catalogRoot, file)))
            .OrderBy(item => item.Id, StringComparer.Ordinal)
            .Select(item =>
            {
                bool included = packaged.Remove(item.Id);
                return Config.Read(item.Id, included ? Path.Combine(root, item.Id) : item.File, included);
            })
            .ToList();
        if (configs.Count == 0 || packaged.Count != 0)
            throw new InvalidDataException("The installed configuration catalog is incomplete.");
        return configs;
    }
}

public enum ProbeState { Supported, Unsupported, Inconclusive }
public sealed record Device(int Id, string Name);
public sealed record Probe(ProbeState State, IReadOnlyList<Device> Devices, string? Diagnostic = null)
{
    public static Probe Parse(string output, int exitCode)
    {
        var error = Regex.Match(output, @"(?im)^[^\r\n]*\b(WindowsML EP initialization failed:[^\r\n]+)");
        string? diagnostic = error.Success ? error.Groups[1].Value.Trim() : exitCode != 0 ? $"CLI exited with code {exitCode}." : null;
        if (exitCode != 0 || error.Success) return new(ProbeState.Inconclusive, [], diagnostic);
        var matches = Regex.Matches(output, @"(?m)^[ \t]*Device ID:[ \t]*(\d+), Device Name:[ \t]*([^\r\n]+)");
        if (matches.Count == 0) return new(ProbeState.Inconclusive, []);
        // The CLI accepts only single-digit device IDs. Do not select an unaddressable device.
        var supported = matches.Cast<Match>().Where(match => match.Groups[2].Value.IndexOf("(not supported", StringComparison.OrdinalIgnoreCase) < 0)
            .Select(match => new Device(int.TryParse(match.Groups[1].Value, out var id) ? id : -1,
                match.Groups[2].Value.Trim())).Where(device => device.Id is >= 0 and <= 9).ToArray();
        return new(supported.Length == 0 ? ProbeState.Unsupported : ProbeState.Supported, supported);
    }
}

public sealed record Selection(Config Config, Device Device);
public sealed record GraphicsAdapter(string Name, uint VendorId, ulong DedicatedMemory);
public sealed record Silicon(string Vendor, string Kind, string Name)
{
    public static string VendorFromId(uint id) => id switch
    {
        0x10de => "NVIDIA", 0x8086 => "Intel", 0x1002 or 0x1022 => "AMD", 0x5143 or 0x17cb => "Qualcomm", _ => ""
    };

    public static string VendorFromName(string value)
    {
        if (Regex.IsMatch(value, @"\b(NVIDIA|GeForce|NVDA)\b", RegexOptions.IgnoreCase)) return "NVIDIA";
        if (Regex.IsMatch(value, @"Intel|AI Boost", RegexOptions.IgnoreCase)) return "Intel";
        if (Regex.IsMatch(value, @"AMD|Ryzen|Radeon", RegexOptions.IgnoreCase)) return "AMD";
        if (Regex.IsMatch(value, @"Qualcomm|Snapdragon|Hexagon|QCOM", RegexOptions.IgnoreCase)) return "Qualcomm";
        return "";
    }
}

public static class Suites
{
    public static IReadOnlyList<string> StandardGroups { get; } =
        ["Agentic / Qwen 3 8B", "Image generation / FLUX.2 Klein 4B", "Language / Phi 4 Mini", "Language / Qwen 3 8B"];

    public static IEnumerable<Config> Candidates(IEnumerable<Config> catalog, BenchmarkPath path) =>
        catalog.Where(config => config.InSuite(path) && StandardGroups.Contains(config.Group))
            .OrderBy(config => config.Id, StringComparer.Ordinal);

    public static IReadOnlyList<Selection> Select(IEnumerable<Config> candidates, IReadOnlyDictionary<string, Probe> probes,
        IReadOnlyList<GraphicsAdapter> adapters)
    {
        return BestPerWorkload(candidates.SelectMany(config =>
                probes.TryGetValue(config.Id, out var probe) && probe.State == ProbeState.Supported
                    ? probe.Devices.Select(device => new Selection(config, device)) : []), adapters);
    }

    public static IReadOnlyList<Selection> Preview(IEnumerable<Config> candidates, IReadOnlyList<Silicon> silicon,
        IReadOnlyList<GraphicsAdapter> adapters)
    {
        var estimates = new List<Selection>();
        foreach (var config in candidates)
        {
            var chips = config.SiliconKinds.Select(kind => silicon.Where(chip => config.IsMatchingChip(chip, kind))
                .ToArray()).ToArray();
            if (chips.Length == 0 || chips.Any(matches => matches.Length == 0)) continue;
            foreach (var device in chips[0])
            {
                var name = string.Join(" + ", new[] { device.Name }.Concat(chips.Skip(1).Select(part => part[0].Name)));
                estimates.Add(new(config, new Device(-1, name)));
            }
        }
        return BestPerWorkload(estimates, adapters);
    }

    public static IReadOnlyList<Silicon> RunSilicon(Selection selection, IReadOnlyList<Silicon> installed)
    {
        var kinds = selection.Config.SiliconKinds;
        var accelerators = kinds.Count(kind => kind != "CPU");
        var reported = selection.Device.Name;
        return kinds.Select(kind =>
        {
            var matches = installed.Where(chip => chip.Kind == kind).ToArray();
            if (kind == "CPU") return matches.FirstOrDefault() ?? new Silicon("", kind, "");
            var named = matches.Where(chip => NamesMatch(chip.Name, reported)).ToArray();
            if (named.Length == 1) return named[0];
            if (named.Length > 1 && named.All(chip => chip.Vendor == named[0].Vendor))
                return new Silicon(named[0].Vendor, kind, reported);
            // A single accelerator's CLI name can identify its vendor even when Windows' inventory has no matching entry.
            if (selection.Device.Id >= 0 && accelerators == 1)
            {
                var reportedVendor = Silicon.VendorFromName(reported);
                if (reportedVendor.Length > 0) return new Silicon(reportedVendor, kind, reported);
            }
            // A generic CLI name cannot distinguish between multiple local adapters.
            return matches.Length == 1 ? matches[0] : new Silicon("", kind, "");
        }).ToArray();
    }

    private static IReadOnlyList<Selection> BestPerWorkload(IEnumerable<Selection> selections,
        IReadOnlyList<GraphicsAdapter> adapters) =>
        selections.GroupBy(selection => selection.Config.Group)
            .OrderBy(group => group.Key, StringComparer.Ordinal)
            .Select(group => group.OrderBy(item => Rank(item, adapters))
                .ThenBy(item => item.Config.Id, StringComparer.Ordinal).ThenBy(item => item.Device.Id).First())
            .ToArray();

    private static (int Tier, int AdapterOrder, int Variant) Rank(Selection item, IReadOnlyList<GraphicsAdapter> adapters)
    {
        var config = item.Config;
        var type = config.DeviceType;
        var vendor = config.VendorId;
        int match = -1;
        var name = item.Device.Name;
        if (type == "GPU")
        {
            for (int i = 0; i < adapters.Count; i++)
            {
                if (NamesMatch(adapters[i].Name, name))
                {
                    match = i;
                    break;
                }
            }
            // Some providers report only a vendor/EP label, not a DXGI adapter name.
            if (match < 0)
            {
                string reportedVendor = Silicon.VendorFromName(name);
                var sameVendor = Enumerable.Range(0, adapters.Count).Where(i => reportedVendor.Length > 0
                    ? Silicon.VendorFromId(adapters[i].VendorId) == reportedVendor : adapters[i].VendorId == vendor).ToArray();
                if (sameVendor.Length == 1) match = sameVendor[0];
            }
        }
        int tier = type switch
        {
            "GPU" when match >= 0 && adapters[match].DedicatedMemory >= 2UL * 1024 * 1024 * 1024 => 0,
            "NPU and GPU" => 1,
            "NPU" => 2,
            "GPU" => 3,
            "NPU_CPU" => 4,
            _ => 5
        };
        // NVFP4 is preferred only when the enumerated adapter is known to be Blackwell.
        bool nvfp4 = config.Id.Contains("_NVFP4");
        bool fp8 = config.Id.Contains("_FP8");
        var gpu = match >= 0 ? adapters[match].Name : item.Device.Name;
        bool blackwell = gpu.IndexOf("Blackwell", StringComparison.OrdinalIgnoreCase) >= 0
            || Regex.IsMatch(gpu, @"RTX\s+50\d{2}\b", RegexOptions.IgnoreCase);
        return (tier, match < 0 ? int.MaxValue : match, nvfp4 ? (blackwell ? 0 : 2) : fp8 ? 1 : 0);
    }

    private static string Normalize(string value) =>
        string.Concat(value.Where(char.IsLetterOrDigit)).ToUpperInvariant();

    private static bool NamesMatch(string adapter, string reported)
    {
        var left = Normalize(adapter);
        var right = Normalize(reported);
        return left.Length >= 4 && right.Length >= 4 && (left.Contains(right) || right.Contains(left));
    }

    public static ProcessStartInfo Command(string root, Config config, string cache, string output,
        bool enumerate, int? deviceId = null)
    {
        var info = new ProcessStartInfo(Path.Combine(root, "mlperf-windows.exe"))
        {
            WorkingDirectory = root, UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true
        };
        var arguments = new List<string> { "--config", Path.Combine(root, config.Id), "--data-dir", cache,
                     "--output-dir", output, "--temp-dir", Path.Combine(output, "temp"), "--pause", "false",
                     "--prompts", "base", "--download_behaviour", "normal" };
        if (enumerate) arguments.Add("--enumerate-devices");
        else if (config.CanOverrideDevice && deviceId is int id)
        {
            arguments.Add("--device-id");
            arguments.Add(id.ToString(System.Globalization.CultureInfo.InvariantCulture));
        }
        info.Arguments = string.Join(" ", arguments.Select(Platform.Quote));
        return info;
    }
}
