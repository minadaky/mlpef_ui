using System.Management;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace MLPerfRunner;

internal sealed record HostSample(double? Cpu, ulong? AvailableMemory, ulong? TotalMemory, double? Gpu, double? Npu,
    double? Battery, string? PowerSource);

internal sealed class HostMetrics : IDisposable
{
    private (ulong Idle, ulong Total)? baseline;
    private nint counters;
    private readonly nint gpu, npu;

    public static string Processor =>
        Registry.GetValue(@"HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor\0", "ProcessorNameString", null)
            as string ?? "CPU model unavailable";

    public static ulong? Memory => GetMemory()?.Total;

    public static string ProcessorVendor =>
        Registry.GetValue(@"HKEY_LOCAL_MACHINE\HARDWARE\DESCRIPTION\System\CentralProcessor\0", "VendorIdentifier", null)
            as string ?? "";

    public static IReadOnlyList<Silicon> NeuralAdapters()
    {
        const string query = "SELECT Name, Manufacturer, PNPDeviceID FROM Win32_PnPEntity WHERE Present=True AND ConfigManagerErrorCode=0 AND " +
            "(Name LIKE '%NPU%' OR Name LIKE '%IPU%' OR Name LIKE '%Neural%' OR Name LIKE '%AI Boost%' OR Name LIKE '%Hexagon%' " +
            "OR Name LIKE '%Ryzen AI%')";
        using var search = new ManagementObjectSearcher(query);
        using var devices = search.Get();
        var result = new List<Silicon>();
        foreach (ManagementBaseObject device in devices)
        {
            using (device)
            {
                string? name = device["Name"] as string;
                if (name is null || !Regex.IsMatch(name, @"\b(NPU|IPU|neural|hexagon|AI boost|Ryzen AI)\b", RegexOptions.IgnoreCase))
                    continue;
                string id = device["PNPDeviceID"] as string ?? "";
                var match = Regex.Match(id, @"VEN_([0-9A-F]{4})", RegexOptions.IgnoreCase);
                var vendor = match.Success
                    ? Silicon.VendorFromId(Convert.ToUInt32(match.Groups[1].Value, 16)) : "";
                if (vendor.Length == 0) vendor = Silicon.VendorFromName($"{name} {device["Manufacturer"]} {id}");
                result.Add(new(vendor, "NPU", name));
            }
        }
        return result.Distinct().ToArray();
    }

    public HostMetrics()
    {
        if (PdhOpenQuery(null, 0, out counters) != 0) { counters = 0; return; }
        gpu = Add(@"\GPU Engine(*)\Utilization Percentage");
        npu = Add(@"\NPU Engine(*)\Utilization Percentage");
    }

    private nint Add(string path) => PdhAddEnglishCounter(counters, path, 0, out var counter) == 0 ? counter : 0;

    public HostSample Sample()
    {
        double? cpu = null;
        if (GetSystemTimes(out var idle, out var kernel, out var user))
        {
            ulong total = kernel + user;
            if (baseline is { } last && total > last.Total && idle >= last.Idle)
                cpu = 1 - (double)(idle - last.Idle) / (total - last.Total);
            baseline = (idle, total);
        }
        var mem = GetMemory();
        bool ready = counters != 0 && PdhCollectQueryData(counters) == 0;
        bool powerAvailable = GetSystemPowerStatus(out var battery);
        string? power = !powerAvailable ? null : battery.Ac == 1 ? "AC power" : battery.Ac == 0 ? "On battery" : null;
        double? charge = powerAvailable && battery.Percent <= 100 && (battery.Flags & 128) == 0
            ? battery.Percent / 100d : null;
        return new(cpu, mem?.Available, mem?.Total, ready ? EngineBusy(gpu) / 100 : null,
            ready ? EngineBusy(npu) / 100 : null, charge, power);
    }

    private static double? EngineBusy(nint counter)
    {
        if (counter == 0) return null;
        uint bytes = 0, count = 0;
        if (PdhGetFormattedCounterArray(counter, 0x200, ref bytes, ref count, 0) != 0x800007d2 ||
            bytes == 0 || bytes > 16 * 1024 * 1024) return null;
        nint buffer = Marshal.AllocHGlobal((int)bytes);
        try
        {
            if (PdhGetFormattedCounterArray(counter, 0x200, ref bytes, ref count, buffer) != 0) return null;
            int stride = Marshal.SizeOf<CounterItem>();
            var engines = new Dictionary<string, double>();
            for (int i = 0; i < count; i++)
            {
                var item = Marshal.PtrToStructure<CounterItem>(buffer + i * stride);
                var name = Marshal.PtrToStringUni(item.Name);
                if (name is null || item.Value.Status > 1 || double.IsNaN(item.Value.Data) || double.IsInfinity(item.Value.Data)) continue;
                var engine = Regex.Replace(name, @"^pid_\d+_", "");
                engines.TryGetValue(engine, out var current);
                engines[engine] = current + item.Value.Data;
            }
            return engines.Count == 0 ? null : engines.Values.Max();
        }
        finally { Marshal.FreeHGlobal(buffer); }
    }

    private static MemoryStatus? GetMemory()
    {
        var info = new MemoryStatus { Length = (uint)Marshal.SizeOf<MemoryStatus>() };
        return GlobalMemoryStatusEx(ref info) ? info : null;
    }

    public void Dispose()
    {
        if (counters != 0) { PdhCloseQuery(counters); counters = 0; }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MemoryStatus
    {
        public uint Length, Load;
        public ulong Total, Available, TotalPageFile, AvailablePageFile, TotalVirtual, AvailableVirtual, AvailableExtended;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct PowerStatus
    {
        public byte Ac, Flags, Percent, Saver;
        public uint Life, FullLife;
    }
    [StructLayout(LayoutKind.Explicit)]
    private struct CounterValue
    {
        [FieldOffset(0)] public uint Status;
        [FieldOffset(8)] public double Data;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct CounterItem
    {
        public nint Name;
        public CounterValue Value;
    }
    [DllImport("kernel32.dll")]
    private static extern bool GetSystemTimes(out ulong idle, out ulong kernel, out ulong user);
    [DllImport("kernel32.dll")]
    private static extern bool GlobalMemoryStatusEx(ref MemoryStatus info);
    [DllImport("kernel32.dll")]
    private static extern bool GetSystemPowerStatus(out PowerStatus status);
    [DllImport("pdh.dll", EntryPoint = "PdhOpenQueryW", CharSet = CharSet.Unicode)]
    private static extern uint PdhOpenQuery(string? source, nuint data, out nint query);
    [DllImport("pdh.dll", EntryPoint = "PdhAddEnglishCounterW", CharSet = CharSet.Unicode)]
    private static extern uint PdhAddEnglishCounter(nint query, string path, nuint data, out nint counter);
    [DllImport("pdh.dll")]
    private static extern uint PdhCollectQueryData(nint query);
    [DllImport("pdh.dll", EntryPoint = "PdhGetFormattedCounterArrayW")]
    private static extern uint PdhGetFormattedCounterArray(nint counter, uint format, ref uint bytes, ref uint count, nint array);
    [DllImport("pdh.dll")]
    private static extern uint PdhCloseQuery(nint query);
}

public static unsafe class Graphics
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Description
    {
        public fixed char Name[128];
        public uint Vendor, Device, Subsystem, Revision;
        public nuint DedicatedVideo, DedicatedSystem, SharedSystem;
        public ulong Luid;
        public uint Flags;
    }

    public static IReadOnlyList<GraphicsAdapter> HighPerformanceFirst()
    {
        Guid factoryId = new("c1b6694f-ff09-44a9-b03c-77900a0a1d17"); // IDXGIFactory6
        Marshal.ThrowExceptionForHR(CreateDXGIFactory1(in factoryId, out nint factory));
        try
        {
            var enumerate = (delegate* unmanaged[Stdcall]<nint, uint, int, Guid*, nint*, int>)(*(nint**)factory)[29];
            Guid adapterId = new("29038f61-3839-4626-91fd-086879011a05"); // IDXGIAdapter1
            var adapters = new List<GraphicsAdapter>();
            for (uint index = 0; ; index++)
            {
                nint adapter;
                int result = enumerate(factory, index, 2 /* HIGH_PERFORMANCE */, &adapterId, &adapter);
                if (result == unchecked((int)0x887a0002)) break; // DXGI_ERROR_NOT_FOUND
                Marshal.ThrowExceptionForHR(result);
                try
                {
                    var getDescription = (delegate* unmanaged[Stdcall]<nint, Description*, int>)(*(nint**)adapter)[10];
                    Description description;
                    Marshal.ThrowExceptionForHR(getDescription(adapter, &description));
                    if ((description.Flags & 2) == 0) // DXGI_ADAPTER_FLAG_SOFTWARE
                        adapters.Add(new(new string(description.Name), description.Vendor, description.DedicatedVideo));
                }
                finally { Marshal.Release(adapter); }
            }
            return adapters;
        }
        finally { Marshal.Release(factory); }
    }

    [DllImport("dxgi.dll", ExactSpelling = true)]
    private static extern int CreateDXGIFactory1(in Guid iid, out nint factory);
}
