using System.Globalization;

namespace MLPerfRunner;

public sealed record ResultMetric(string Name, string Value);
public sealed record ResultCategory(string Name, IReadOnlyList<ResultMetric> Metrics, bool IsAgentic);

internal sealed record SavedResult(string ConfigId, string File, string? Device, ResultCard? Result, string? Error);
internal sealed record ResultCard(string Model, string Workload, string Provider, bool Success, string? Error,
    IReadOnlyList<ResultMetric> Summary, IReadOnlyList<ResultCategory> Categories, IReadOnlyList<ResultMetric> ImageDetails,
    IReadOnlyList<ResultMetric> Metadata)
{
    public bool ShowCategoriesInline => Summary.Count == 0 && Workload == "Agentic" && Categories.Count > 0;
}

public static class Results
{
    public static Dictionary<string, object>[] Open(string output)
    {
        var text = File.ReadAllText(Path.Combine(output, "results.json"));
        if (string.IsNullOrWhiteSpace(text)) throw new InvalidDataException("results.json is empty.");
        try { return [Json.Read(text)]; }
        catch (InvalidDataException)
        {
            // MLPerf writes one JSON object per result, with multiple lines when more than one device runs.
            var lines = text.Split('\n').Where(line => !string.IsNullOrWhiteSpace(line)).ToArray();
            if (lines.Length < 2) throw;
            return lines.Select(Json.Read).ToArray();
        }
    }

    internal static SavedResult[] Load(RunEntry entry) => entry.Record.Configs.SelectMany((id, index) =>
    {
        var directory = Path.Combine(entry.Directory, $"config-{index + 1}");
        var file = Path.Combine(directory, "results.json");
        var device = entry.Record.Devices is { } devices && index < devices.Length ? devices[index] : null;
        try
        {
            return Open(directory).Select(json =>
            {
                var name = json.TryGetValue("EP Configuration", out var ep) && ep is Dictionary<string, object> configuration
                    ? configuration.OptionalText("device_name") : null;
                return new SavedResult(id, file, string.IsNullOrWhiteSpace(name) ? device : name, Parse(json), null);
            }).ToArray();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException)
        {
            return new[] { new SavedResult(id, file, device, null, $"Could not read results.json: {ex.Message}") };
        }
    }).ToArray();

    internal static ResultCard Parse(Dictionary<string, object> json)
    {
        bool image = json.TryGetValue("Is Image Benchmark", out var imageFlag) && imageFlag is true;
        var categories = Categories(json);
        string workload = image ? "Image generation" : categories.Any(category => category.IsAgentic) ? "Agentic" : "Language";
        string Read(string key) => json.TryGetValue(key, out var item) && item is not null && item.ToString() is { Length: > 0 } text
            ? text : "Not reported";
        var metadata = new List<ResultMetric> { new("Scenario", json.Text("Scenario Name")) };
        if (json.TryGetValue("Results Verified", out var verified) && verified is true) metadata.Add(new("Results", "Verified"));
        metadata.Add(new("Duration", Read("Benchmark Duration")));
        metadata.Add(new("Iterations / warmup", $"{Read("Iterations")} / {Read("WarmUp")}"));
        metadata.Add(new("Recorded CPU", Read("SysInfo_CPUModel")));
        if (json.TryGetValue("SysInfo_RAMTotal", out var memory) && IsNumber(memory))
            metadata.Add(new("Recorded memory", $"{Convert.ToDouble(memory) / (1024d * 1024 * 1024):0.#} GB"));
        metadata.Add(new("Client build", Read("BuildVer")));
        return new(json.Text("Model Name"), workload, json.OptionalText("Execution Provider Name") ?? "Provider not reported",
            json.Required<bool>("Benchmark Success"), json.OptionalText("Error Message"), Metrics(json, image), categories,
            image ? ReadMetrics(json, ["Min End-to-End Seconds", "Max End-to-End Seconds", "Stdev End-to-End Seconds",
                "First Step Seconds", "Setup Load Seconds", "Setup Warmup Seconds"]) : [], metadata);
    }

    public static IReadOnlyList<ResultMetric> Metrics(Dictionary<string, object> json, bool imageSummary) =>
        imageSummary ? ReadMetrics(json, ["Images Per Minute", "Avg End-to-End Seconds", "Steps Per Second"])
        : json.TryGetValue("overall_results", out var value) && value is not null ? ReadMetrics(Json.Object(value)) : [];

    public static IReadOnlyList<ResultCategory> Categories(Dictionary<string, object> json) =>
        json.TryGetValue("category_results", out var value) && value is not null
            ? Json.Object(value).OrderBy(item => item.Key, StringComparer.Ordinal).Select(item =>
            {
                var category = Json.Object(item.Value);
                return new ResultCategory(item.Key, ReadMetrics(category),
                    category.TryGetValue("Is Agentic", out var flag) && flag is true);
            }).ToArray() : [];

    private static ResultMetric[] ReadMetrics(Dictionary<string, object> metrics, string[]? names = null) =>
        (names ?? metrics.Keys.Where(name => name != "Is Agentic").OrderBy(name => name, StringComparer.Ordinal).ToArray())
        .Where(name => metrics.TryGetValue(name, out var value) && value is not null).Select(name => Format(name, metrics[name])).ToArray();

    private static bool IsNumber(object value) => value is int or long or double or decimal;

    private static ResultMetric Format(string name, object value)
    {
        var unit = name switch
        {
            "Geomean 2nd+ Token Generation Rate" or "Avg 2nd+ Token Generation Rate" => " tokens/s",
            "Avg Generated Tokens" or "Avg Input Tokens" or "Context Window Size" => " tokens",
            "Images Per Minute" => " images/min",
            "Steps Per Second" => " steps/s",
            "Geomean Time to First Token" or "Avg Time to First Token" or "Avg Expected Duration" or
                "Avg Tools Duration" or "Avg VLM Calls Duration" or "Avg Inference Duration" => " s",
            _ when name.EndsWith(" Seconds", StringComparison.Ordinal) => " s",
            _ => " unit not specified"
        };
        if (!IsNumber(value)) throw new InvalidDataException($"Invalid numeric value for {name}.");
        return new(name, Convert.ToDouble(value).ToString("0.###", CultureInfo.CurrentCulture) + unit);
    }
}
