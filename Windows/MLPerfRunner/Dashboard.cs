using System.Globalization;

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

internal sealed record UtilizationTile(string Title, double? Fraction, string Detail, string ToolTip,
    string? PowerSource = null, bool IsPower = false)
{
    public bool HasValue => Fraction.HasValue;
    public bool HasPowerSource => PowerSource is not null;
    public bool IsAcPower => PowerSource == "AC power";
    public string Reading => Fraction is double value ? $"{value:P0}" : "\u2014";
    public string AccessibleName => $"{Title}, " +
        (HasValue ? $"{Reading}, " : "") + (PowerSource ?? Detail);

    public string? ArcPath
    {
        get
        {
            if (Fraction is not double value || value <= 0) return null;
            // Two arcs also handle a full circle, whose start and end points coincide.
            double middle = Math.PI * value, end = 2 * middle;
            return string.Format(CultureInfo.InvariantCulture,
                "M23,2 A21,21 0 0 1 {0},{1} A21,21 0 0 1 {2},{3}",
                23 + 21 * Math.Sin(middle), 23 - 21 * Math.Cos(middle),
                23 + 21 * Math.Sin(end), 23 - 21 * Math.Cos(end));
        }
    }

    public static UtilizationTile[] From(HostSample? sample)
    {
        string missing = sample is null ? "Sampling..." : "Unavailable";
        const double bytesPerGiB = 1024d * 1024 * 1024;
        double? memoryUsed = null;
        string available = missing;
        if (sample is { AvailableMemory: ulong free, TotalMemory: ulong total } && total > 0 && free <= total)
        {
            memoryUsed = 1 - (double)free / total;
            available = $"{free / bytesPerGiB:0.0} GiB available";
        }
        double? Normalize(double? value) => value is double fraction && !double.IsNaN(fraction) && !double.IsInfinity(fraction)
            ? Math.Min(1, Math.Max(0, fraction)) : null;
        UtilizationTile Percent(string title, double? value, string detail, string tooltip)
        {
            var fraction = Normalize(value);
            return new(title, fraction, fraction.HasValue ? detail : missing, tooltip);
        }
        var battery = Normalize(sample?.Battery);
        return
        [
            Percent("CPU", sample?.Cpu, "Busy", "System-wide CPU time spent busy across all cores."),
            Percent("RAM used", memoryUsed, available, "RAM used is total minus available physical memory."),
            Percent("GPU", sample?.Gpu, "Active", "System-wide activity of the busiest reported GPU engine."),
            Percent("NPU", sample?.Npu, "Active", "NPU activity when the driver exposes a supported counter."),
            new(battery.HasValue ? "Battery" : "Power", battery, battery.HasValue ? "Charge" : missing,
                "Current power source and battery charge, when available.", sample?.PowerSource, !battery.HasValue)
        ];
    }
}
