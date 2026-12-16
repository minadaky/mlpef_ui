using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace MLPerfRunner;

public sealed record RunRecord(string Title, DateTimeOffset Started, string Status, string[] Configs, string[] Skipped,
    string? Error = null, string[]? Devices = null)
{
    public void Save(string directory)
    {
        var metadata = Path.Combine(directory, "run.json");
        var stage = Path.Combine(directory, "run.json.tmp");
        File.WriteAllText(stage, Json.Write(new
        {
            Title, Started = Started.ToString("O", CultureInfo.InvariantCulture), Status, Configs, Skipped, Error, Devices
        }));
        if (File.Exists(metadata)) File.Replace(stage, metadata, null);
        else File.Move(stage, metadata);
    }

    public static RunRecord Load(string directory)
    {
        // Allow the owning process to publish an updated run.json while another window is reading it.
        using var stream = new FileStream(Path.Combine(directory, "run.json"), FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
        using var reader = new StreamReader(stream);
        var data = Json.Read(reader.ReadToEnd());
        if (!DateTimeOffset.TryParseExact(data.Text("Started"), "O", CultureInfo.InvariantCulture,
                DateTimeStyles.None, out var started))
            throw new InvalidDataException("Run metadata has an invalid timestamp.");
        return new(data.Text("Title"), started, data.Text("Status"), data.TextArray("Configs"), data.TextArray("Skipped"),
            data.OptionalText("Error"), data.TryGetValue("Devices", out var devices) && devices is not null
                ? data.TextArray("Devices") : null);
    }
}

public sealed record RunEntry(string Directory, RunRecord Record)
{
    public string Summary => $"{Record.Started:g}  |  {Record.Status}";
    public bool HasResults => Record.Status.StartsWith("Completed", StringComparison.Ordinal) && Record.Configs.Length > 0;
}

public sealed record ActivityView(string Status, string Context, string Detail, string Text, double? Fraction);

public sealed class Activity
{
    private readonly object gate = new();
    private readonly StringBuilder tail = new();
    private string status = "Ready when you are", context = "", detail = "", target = "", subject = "";
    private double? fraction;
    private int inferences;

    public ActivityView Snapshot()
    {
        lock (gate) return new(status, context, detail, tail.ToString(), fraction);
    }

    public void Stage(string title, string context = "", string model = "", string device = "")
    {
        lock (gate)
        {
            status = title;
            this.context = context;
            detail = target = device;
            subject = model;
            fraction = null;
            inferences = 0;
        }
    }

    public void Append(string raw, bool curate)
    {
        lock (gate)
        {
            tail.AppendLine(raw);
            if (tail.Length > 160_000) tail.Remove(0, tail.Length - 128_000);
            if (!curate) return;
            string line = Regex.Replace(raw, @"\x1B\[[0-?]*[ -/]*[@-~]", "").Trim();
            if (line.StartsWith("Finished running scenario ", StringComparison.Ordinal))
                (status, fraction) = ($"Finalizing {subject}", null);
            if (inferences > 0) return;
            var task = Regex.Match(line, @"^Download (.+) \(Task (\d+)/(\d+)\) finished in ");
            if (task.Success && int.TryParse(task.Groups[2].Value, out var done) &&
                int.TryParse(task.Groups[3].Value, out var total) && total > 0 && done <= total)
            {
                (status, fraction) = ($"Downloading assets for {subject}", (double)done / total);
                detail = $"{done}/{total} files processed | Last: {task.Groups[1].Value}";
            }
            else if (line == "Checking disk space before downloading...") (status, fraction) = ("Checking disk space", null);
            else if (line == "Downloading necessary files...") (status, fraction) = ($"Downloading assets for {subject}", null);
            else if (line == "Unpacking downloaded files...") (status, fraction) = ("Unpacking files", null);
            else if (line == "Verifying files...") (status, fraction) = ("Verifying files", null);
            else if (line.StartsWith("Preparing", StringComparison.Ordinal)) (status, fraction) = ($"Preparing {subject}", null);
            else if (line.StartsWith("Running benchmarks for EPs", StringComparison.Ordinal))
                (status, fraction) = ($"Running {subject}", null);
            if (fraction is null) detail = target;
        }
    }

    public void Executor(string line)
    {
        var match = Regex.Match(line, @"^\[[^\]]+\]\s+\S+\s+(?:TRACE|DEBUG|INFO|WARN|ERROR|FATAL)\s+- (.*)$");
        if (!match.Success) return;
        lock (gate)
        {
            if (status.StartsWith("Finalizing ", StringComparison.Ordinal)) return;
            var message = match.Groups[1].Value;
            if (message == "power_begin") (status, fraction, detail) = ($"Running inference {++inferences} for {subject}", null, target);
            else if (message == "Running tools") (status, fraction) = ($"Running agentic tools for {subject}", null);
            else if (message == "Running agentic inference") (status, fraction) = ($"Running {subject}", null);
            else if (message.StartsWith("Validating prompt results ", StringComparison.Ordinal))
                (status, fraction) = ($"Validating {subject} prompt results", null);
        }
    }
}

public sealed class RunEngine(string runtime, string storage, Activity activity)
{
    public async Task<RunEntry> RunAsync(string title, IReadOnlyList<Config> candidates, IReadOnlyList<GraphicsAdapter> adapters,
        bool checkOnly, bool autoSelect, CancellationToken token,
        IProgress<IReadOnlyDictionary<string, Probe>>? deviceProgress = null,
        IReadOnlyList<string>? packagedGroups = null)
    {
        if (candidates.Count == 0) throw new InvalidOperationException("No packaged configurations are available.");
        Directory.CreateDirectory(storage);
        using var runLock = new FileStream(Path.Combine(storage, ".benchmark.lock"), FileMode.OpenOrCreate,
            FileAccess.ReadWrite, FileShare.None);
        var started = DateTimeOffset.Now;
        var label = string.Concat(title.Select(ch => Path.GetInvalidFileNameChars().Contains(ch) ? '-' : ch));
        var stamp = started.ToString("yyyy-MM-dd_HH-mm-ss.fff", CultureInfo.InvariantCulture);
        var suffix = Guid.NewGuid().ToString("N").Substring(0, 8);
        var directory = Path.Combine(storage, "Runs", $"{label} - {stamp} - {suffix}");
        Directory.CreateDirectory(directory);
        using var entryLock = LockEntry(directory);
        var cache = Path.Combine(storage, "Cache");
        Directory.CreateDirectory(cache);
        var record = new RunRecord(title, started, "Running", [], []);
        record.Save(directory);
        try
        {
            using var suiteLog = File.CreateText(Path.Combine(directory, "console.log"));
            suiteLog.AutoFlush = true;
            var probes = new Dictionary<string, Probe>();
            if (autoSelect || checkOnly)
            {
                for (int i = 0; i < candidates.Count; i++)
                {
                    token.ThrowIfCancellationRequested();
                    var config = candidates[i];
                    activity.Stage($"Checking device support for {config.Model}",
                        $"Device check {i + 1}/{candidates.Count} | {config.Workload}", config.Model,
                        $"{config.SiliconType} | {config.ApiTitle}");
                    var result = await Execute(config, cache, Path.Combine(directory, $"probe-{i + 1}"),
                        suiteLog, enumerate: true, device: null, token);
                    var probe = Probe.Parse(result.ProbeOutput, result.ExitCode);
                    probes.Add(config.Id, probe);
                    suiteLog.WriteLine($"{config.Id}: {probe.State} (exit {result.ExitCode})");
                }
                deviceProgress?.Report(probes);
            }
            if (checkOnly)
            {
                string[] notVerified = candidates.Where(config => probes[config.Id].State != ProbeState.Supported)
                    .Select(config => $"{config.Id}: {probes[config.Id].Diagnostic ?? probes[config.Id].State.ToString()}").ToArray();
                record = record with { Status = probes.Values.Any(probe => probe.State == ProbeState.Supported)
                    ? (notVerified.Length == 0 ? "Devices verified" : "Some devices verified") : "No devices verified",
                    Skipped = notVerified };
            }
            else
            {
                var selected = autoSelect ? Suites.Select(candidates, probes, adapters)
                    : [new Selection(candidates.Single(), new Device(-1, "Config default"))];
                var skipped = autoSelect ? Suites.StandardGroups.Where(group => !selected.Any(item => item.Config.Group == group))
                    .Select(group => group + (candidates.Any(config => config.Group == group)
                        ? ": no verified device; see the probe logs."
                        : packagedGroups?.Contains(group) == true ? ": no matching device; use Check device to verify support."
                        : ": not packaged for this benchmark path.")).ToArray() : [];
                record = record with
                {
                    Configs = selected.Select(item => item.Config.Id).ToArray(), Skipped = skipped,
                    Devices = selected.Select(DeviceLabel).ToArray()
                };
                record.Save(directory);
                foreach (string reason in skipped) suiteLog.WriteLine(reason);
                if (selected.Count == 0)
                {
                    var diagnostic = probes.Values.Select(probe => probe.Diagnostic).FirstOrDefault(message => message is not null);
                    throw new InvalidOperationException(diagnostic is null
                        ? "No applicable device was verified. See the run's probe logs for provider errors."
                        : $"No applicable device was verified. {diagnostic} See the run's probe logs for details.");
                }
                for (int i = 0; i < selected.Count; i++)
                {
                    token.ThrowIfCancellationRequested();
                    var (config, device) = selected[i];
                    var output = Path.Combine(directory, $"config-{i + 1}");
                    activity.Stage($"Starting {config.Model}", $"Config {i + 1}/{selected.Count} | {config.Workload}",
                        config.Model, $"{config.SiliconType} | {config.ApiTitle} | {DeviceLabel(selected[i])}");
                    var result = await Execute(config, cache, output, suiteLog, enumerate: false,
                        device: device.Id < 0 ? null : device.Id, token);
                    if (result.ExitCode != 0)
                        throw new InvalidOperationException($"{config.Group} failed (exit {result.ExitCode}). Remaining configs were not run.");
                    if (Results.Open(output).Any(json => !json.Required<bool>("Benchmark Success")))
                        throw new InvalidOperationException($"{config.Group}: benchmark reported failure. Remaining configs were not run.");
                }
                record = record with { Status = skipped.Length == 0 ? "Completed" : "Completed with unavailable workloads" };
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            record = record with { Status = "Cancelled" };
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException or
            Win32Exception or InvalidDataException or KeyNotFoundException)
        {
            record = record with { Status = "Failed", Error = ex.Message };
            activity.Append(ex.Message, curate: false);
        }
        record.Save(directory);
        activity.Stage(record.Error ?? record.Status);
        return new(directory, record);
    }

    public static FileStream LockEntry(string directory) =>
        new(Path.Combine(directory, ".run.lock"), FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);

    private static string DeviceLabel(Selection selection) => selection.Device.Id < 0 ? selection.Device.Name
        : selection.Config.CanOverrideDevice ? $"{selection.Device.Name} (CLI device {selection.Device.Id})"
        : "Provider-selected device";

    private async Task<(int ExitCode, string ProbeOutput)> Execute(Config config, string cache, string output,
        StreamWriter suiteLog, bool enumerate, int? device, CancellationToken token)
    {
        Directory.CreateDirectory(Path.Combine(output, "temp"));
        using var log = File.CreateText(Path.Combine(output, "console.log"));
        log.AutoFlush = true;
        using var process = new Process { StartInfo = Suites.Command(runtime, config, cache, output, enumerate, device) };
        var command = Platform.Quote(process.StartInfo.FileName) + " " + process.StartInfo.Arguments;
        suiteLog.WriteLine($"\n--- {config.Id} ---\n{command}");
        activity.Append(command, curate: false);
        var probeOutput = new StringBuilder();
        using var job = new ProcessJob();
        token.ThrowIfCancellationRequested();
        if (!process.Start()) throw new InvalidOperationException("MLPerf Client did not start.");
        try { job.Attach(process); }
        catch (Win32Exception)
        {
            if (!process.HasExited) { process.Kill(); process.WaitForExit(); throw; }
        }
        using var registration = token.Register(job.Stop);
        process.StandardInput.Close();
        using var watch = CancellationTokenSource.CreateLinkedTokenSource(token);
        var executor = enumerate ? Task.CompletedTask : WatchExecutor(output, watch.Token);
        var writeGate = new object();
        async Task Drain(StreamReader reader)
        {
            try
            {
                while (await reader.ReadLineAsync() is { } line)
                {
                    lock (writeGate)
                    {
                        log.WriteLine(line);
                        suiteLog.WriteLine(line);
                        activity.Append(line, curate: !enumerate);
                        if (enumerate && (line.TrimStart().StartsWith("Device ID:", StringComparison.Ordinal) ||
                            line.Contains("WindowsML EP initialization failed:"))) probeOutput.AppendLine(line);
                    }
                }
            }
            catch (IOException) { job.Stop(); throw; }
        }
        // Read both streams concurrently so a full stderr pipe cannot block stdout or exit.
        var exit = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        process.Exited += (_, _) => exit.TrySetResult(true);
        process.EnableRaisingEvents = true;
        if (process.HasExited) exit.TrySetResult(true);
        try
        {
            var stdout = Drain(process.StandardOutput);
            var stderr = Drain(process.StandardError);
            await exit.Task;
            // A descendant can inherit the pipes and keep them open after the CLI exits.
            job.Stop();
            await Task.WhenAll(stdout, stderr);
        }
        finally { watch.Cancel(); await executor; }
        token.ThrowIfCancellationRequested();
        return (process.ExitCode, probeOutput.ToString());
    }

    private async Task WatchExecutor(string directory, CancellationToken token)
    {
        var offsets = new Dictionary<string, long>(StringComparer.OrdinalIgnoreCase);
        try
        {
            while (!token.IsCancellationRequested)
            {
                foreach (var file in Directory.EnumerateFiles(directory, "*_executor.log"))
                {
                    using var stream = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                    offsets.TryGetValue(file, out var offset);
                    stream.Position = offset <= stream.Length ? offset : 0;
                    var bytes = new byte[64 * 1024];
                    int count = stream.Read(bytes, 0, bytes.Length);
                    if (count == 0) continue;
                    int end = Array.LastIndexOf(bytes, (byte)'\n', count - 1, count);
                    if (end < 0)
                    {
                        if (count == bytes.Length) offsets[file] = stream.Position;
                        continue;
                    }
                    offsets[file] = stream.Position - count + end + 1;
                    foreach (var line in Encoding.UTF8.GetString(bytes, 0, end + 1).Split('\n'))
                        activity.Executor(line.TrimEnd('\r'));
                }
                await Task.Delay(350, token);
            }
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { }
        catch (IOException ex) { activity.Append($"Detailed executor progress unavailable: {ex.Message}", curate: false); }
        catch (UnauthorizedAccessException ex) { activity.Append($"Detailed executor progress unavailable: {ex.Message}", curate: false); }
    }
}

internal sealed class ProcessJob : IDisposable
{
    private readonly SafeFileHandle handle;

    public ProcessJob()
    {
        handle = CreateJobObject(IntPtr.Zero, null);
        if (handle.IsInvalid) throw new Win32Exception();
        var info = new ExtendedLimit { Basic = new BasicLimit { Flags = 0x2000 /* KILL_ON_JOB_CLOSE */ } };
        if (!SetInformationJobObject(handle, 9, ref info, (uint)Marshal.SizeOf<ExtendedLimit>()))
        {
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new Win32Exception(error, "Could not configure the benchmark process job.");
        }
    }

    public void Attach(Process process)
    {
        if (!AssignProcessToJobObject(handle, process.Handle))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not track the benchmark process tree.");
    }

    public void Stop()
    {
        if (!TerminateJobObject(handle, 1))
            Trace.TraceError("Could not stop the MLPerf process job: {0}", Marshal.GetLastWin32Error());
    }

    public void Dispose() => handle.Dispose();

    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimit
    {
        public long ProcessTime, JobTime;
        public uint Flags;
        public nuint MinimumWorkingSet, MaximumWorkingSet;
        public uint ActiveProcesses;
        public nuint Affinity;
        public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimit
    {
        public BasicLimit Basic;
        public ulong ReadOperations, WriteOperations, OtherOperations, ReadBytes, WriteBytes, OtherBytes;
        public nuint ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string? name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(SafeFileHandle job, int type, ref ExtendedLimit info, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool TerminateJobObject(SafeFileHandle job, uint exitCode);
}
