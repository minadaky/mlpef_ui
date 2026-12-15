namespace MLPerfRunner;

internal sealed record ConfigRow(Config Config, bool CanRun, string Availability, string Details);

internal sealed record ChipBadge(string Label, string ToolTip)
{
    public static ChipBadge From(Silicon chip) =>
        new($"{chip.Vendor} {chip.Kind}".Trim(),
            chip.Name.Length == 0 ? $"Specific {chip.Kind} not reported" : chip.Name);
}

internal sealed record WorkloadRow(string Model, string Workload, IReadOnlyList<ChipBadge> Chips, string Availability,
    string Api, string ToolTip)
{
    public bool IsImage => Workload == "Image generation";
    public string AccessibleName => $"{Model}, {Workload}, " +
        $"{(Chips.Count == 0 ? Availability : string.Join(", ", Chips.Select(chip => chip.Label)))}, {Api}";
}

internal sealed record UtilizationTile(string Title, string Reading, string ToolTip, bool HasValue)
{
    public string AccessibleName => $"{Title}, {Reading}";

    public static UtilizationTile[] From(HostSample? sample, string elapsed)
    {
        string missing = sample is null ? "Sampling..." : "Unavailable";
        const double bytesPerGiB = 1024d * 1024 * 1024;
        string? available = sample is { AvailableMemory: ulong free, TotalMemory: ulong total } ?
            $"{free / bytesPerGiB:0.0} / {total / bytesPerGiB:0.#} GiB" : null;
        string? power = sample?.PowerSource == "AC power" ? "Plugged in" : sample?.PowerSource;
        if (sample?.Battery is double charge)
            power = power is null ? $"{charge:P0} battery" : $"{power} \u00B7 {charge:P0}";
        UtilizationTile Percent(string title, double? value, string tooltip) =>
            new(title, value is double fraction ? $"{Math.Min(1, Math.Max(0, fraction)):P0}" : missing, tooltip, value.HasValue);
        return
        [
            Percent("CPU busy", sample?.Cpu, "System-wide CPU time spent busy."),
            new("RAM available", available ?? missing, "Available and total physical memory.", available is not null),
            Percent("GPU activity", sample?.Gpu, "Activity of the busiest reported GPU engine."),
            Percent("NPU activity", sample?.Npu, "NPU activity when the driver exposes a supported counter."),
            new("Power source", power ?? missing, "Current power source and battery charge.", power is not null),
            new("Run elapsed", elapsed.Length == 0 ? "No run yet" : elapsed, "Elapsed time for the current run.", elapsed.Length != 0)
        ];
    }
}
