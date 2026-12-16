using System.ComponentModel;
using System.Diagnostics;
using System.Management;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;

namespace MLPerfRunner;

public partial class MainWindow : Window
{
    private readonly string storage;
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(300) };
    private IReadOnlyList<GraphicsAdapter> adapters = [];
    private List<Silicon> silicon = [];
    private List<Config> catalog = [];
    private readonly Dictionary<string, Probe> probes = new();
    private RuntimeManifest? manifest;
    private string? runtime;
    private string? runtimeError;
    private string? installationMessage;
    private string? installationError;
    private bool canInstallHere;
    private Activity activity = new();
    private CancellationTokenSource? operation;
    private bool installing, closing, ready, hardwareReady;
    private DateTimeOffset? started, lastMetrics;
    private HostMetrics? metrics;
    private double? installationFraction;

    public MainWindow() : this(Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MLPerf Runner")) { }

    internal MainWindow(string storage)
    {
        this.storage = storage;
        InitializeComponent();
        try
        {
            var state = DisclosureState.Load(Path.Combine(storage, "ui-state.json"));
            HistoryPanel.IsExpanded = state.HistoryExpanded;
            AdvancedPanel.IsExpanded = state.AdvancedExpanded;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException)
        {
            activity.Append($"Could not restore section preferences: {ex.Message}", false);
            Error($"Could not restore section preferences: {ex.Message}");
        }
    }

    private async void WindowLoaded(object sender, RoutedEventArgs e)
    {
        if (ready) return;
        ready = true;
        Workload.ItemsSource = new[] { "All workloads", "Language", "Agentic", "Image generation", "Vision + language" };
        Category.ItemsSource = new[] { "All categories", "Standard", "Extended", "Experimental" };
        Workload.SelectedIndex = Category.SelectedIndex = 0;
        timer.Tick += (_, _) => RenderFooter();
        timer.Start();
        try { adapters = Graphics.HighPerformanceFirst(); }
        catch (COMException ex) { activity.Append($"Windows could not enumerate graphics adapters: {ex.Message}", false); }
        string processor = HostMetrics.Processor.Trim();
        ProcessorText.Text = processor;
        var cpuVendor = Silicon.VendorFromName($"{HostMetrics.ProcessorVendor} {processor}");
        silicon = adapters.Select(adapter => new Silicon(Silicon.VendorFromId(adapter.VendorId), "GPU", adapter.Name))
            .Distinct().Prepend(new(cpuVendor, "CPU", processor)).ToList();
        RefreshHardware();
        try
        {
            manifest = RuntimeManifest.Load();
            string shared = Path.Combine(storage, "Runtime", manifest.Version, RuntimeManifest.Platform);
            runtime = Path.GetFullPath(Environment.GetEnvironmentVariable("MLPERF_RUNTIME_DIR") ?? shared);
            canInstallHere = string.Equals(runtime, shared, StringComparison.OrdinalIgnoreCase);
        }
        catch (Exception ex) when (ex is IOException or ArgumentException or InvalidDataException or PlatformNotSupportedException)
        {
            runtimeError = ex.Message;
        }
        ReloadCatalog();
        LoadHistory();
        var setup = CanDownload ? InstallRuntime() : Task.CompletedTask;
        try
        {
            var neural = await Task.Run(HostMetrics.NeuralAdapters);
            if (IsLoaded && !closing) silicon.AddRange(neural);
        }
        catch (Exception ex) when (ex is ManagementException or COMException or UnauthorizedAccessException)
        {
            activity.Append($"Windows could not enumerate neural processors: {ex.Message}", false);
        }
        if (IsLoaded && !closing)
        {
            hardwareReady = true;
            RefreshHardware();
            RefreshControls();
        }
        await setup;
    }

    private void RefreshHardware()
    {
        var memory = HostMetrics.Memory is ulong bytes ? $"{bytes / (1024d * 1024 * 1024):F0} GB memory" : "RAM unavailable";
        var accelerators = silicon.Where(chip => chip.Kind != "CPU").Select(chip =>
            chip.Name.IndexOf(chip.Kind, StringComparison.OrdinalIgnoreCase) >= 0 ? chip.Name : $"{chip.Kind}: {chip.Name}");
        HardwareText.Text = $"{memory}   \u00B7   Windows build {Environment.OSVersion.Version.Build}   \u00B7   {Platform.NativeArchitecture}";
        AcceleratorText.Text = string.Join("   \u00B7   ", accelerators.DefaultIfEmpty(
            hardwareReady ? "No hardware accelerators reported by Windows" : "Detecting accelerators..."));
    }

    private void ReloadCatalog()
    {
        probes.Clear();
        if (runtime is not null && manifest is not null)
        {
            try
            {
                catalog = Config.Load(runtime, RuntimeManifest.Platform, manifest);
                runtimeError = null;
                installationError = installationMessage = null;
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException or
                KeyNotFoundException or InvalidOperationException or ArgumentOutOfRangeException)
            {
                catalog = [];
                runtimeError = Directory.Exists(runtime) ? $"Runtime not ready: {ex.Message}" :
                    $"MLPerf Client {manifest.Version} is not installed at {runtime}.";
            }
        }
        RefreshControls();
    }

    private bool CanDownload => canInstallHere && runtimeError is not null && runtime is not null &&
        !Directory.Exists(runtime) && !File.Exists(runtime);

    private void RefreshControls()
    {
        RefreshWorkloads();
        SetupButton.Visibility = runtimeError is not null && operation is null ? Visibility.Visible : Visibility.Collapsed;
        SetupButton.Content = CanDownload ? "Retry" : "Reload";
        bool readyToRun = hardwareReady && runtimeError is null && operation is null;
        BaseButton.IsEnabled = readyToRun && Suites.Candidates(catalog, BenchmarkPath.WindowsML).Any(Matches);
        IhvButton.IsEnabled = readyToRun && Suites.Candidates(catalog, BenchmarkPath.Ihv).Any(Matches);
        ProbeButton.IsEnabled = readyToRun && (Suites.Candidates(catalog, BenchmarkPath.WindowsML).Any() ||
            Suites.Candidates(catalog, BenchmarkPath.Ihv).Any());
        StopButton.Visibility = operation is null ? Visibility.Collapsed : Visibility.Visible;
        StopButton.Content = installing ? "Cancel" : "Stop";
        StopButton.IsEnabled = operation?.IsCancellationRequested == false;
        FilterCatalog();
        RenderFooter();
    }

    private void RefreshWorkloads()
    {
        Update(BenchmarkPath.WindowsML, BaseWorkloads);
        Update(BenchmarkPath.Ihv, IhvWorkloads);

        void Update(BenchmarkPath path, ItemsControl rows)
        {
            var configs = Suites.Candidates(catalog, path).ToArray();
            var verified = Suites.Select(configs, probes, adapters).ToDictionary(item => item.Config.Group);
            var estimated = Suites.Preview(configs.Where(config => !probes.ContainsKey(config.Id)), silicon, adapters)
                .ToDictionary(item => item.Config.Group);
            rows.ItemsSource = Suites.StandardGroups.Select(group =>
            {
                var separator = group.IndexOf(" / ", StringComparison.Ordinal);
                var (model, workload) = (group.Substring(separator + 3), group.Substring(0, separator));
                bool confirmed = verified.TryGetValue(group, out var selection);
                if (confirmed || estimated.TryGetValue(group, out selection))
                {
                    var config = selection!.Config;
                    var chips = Suites.RunSilicon(selection, silicon).Select(ChipBadge.From).ToArray();
                    return new WorkloadRow(model, workload, chips, "", config.ApiTitle,
                        $"{(confirmed ? "Verified by MLPerf Client" : "Estimated from detected hardware")}: {selection.Device.Name}");
                }
                var candidates = configs.Where(config => config.Group == group).ToArray();
                bool pending = candidates.Any(config => Matches(config) && !probes.ContainsKey(config.Id));
                string text = catalog.Count == 0 ? "Runtime needed" : candidates.Length == 0 ? "Not packaged" :
                    !hardwareReady ? "Detecting hardware" : pending ? "Pending device check" :
                    candidates.Any(config => probes.ContainsKey(config.Id)) ? "No verified device" : "No matching device";
                return new WorkloadRow(model, workload, [], text, pending && path == BenchmarkPath.WindowsML ? "WinML" : "", text);
            }).ToArray();
        }
    }

    private async void SetupClick(object sender, RoutedEventArgs e)
    {
        if (CanDownload) await InstallRuntime();
        else ReloadCatalog();
    }

    private async Task InstallRuntime()
    {
        if (operation is not null || manifest is null || runtime is null || !CanDownload) return;
        installing = true;
        installationError = null;
        installationFraction = null;
        installationMessage = "Preparing runtime download...";
        using var source = new CancellationTokenSource();
        operation = source;
        activity = new Activity();
        activity.Stage(installationMessage);
        RefreshControls();
        var target = runtime;
        var installer = new RuntimeInstaller(manifest, RuntimeManifest.Platform);
        var reporter = new Progress<InstallProgress>(update =>
        {
            if (operation != source || source.IsCancellationRequested) return;
            activity.Stage(update.Message);
            installationMessage = update.Message;
            installationFraction = update.Fraction;
            RenderFooter();
        });
        try
        {
            await Task.Run(() => installer.InstallAsync(target, reporter, source.Token));
            ReloadCatalog();
            activity.Stage(runtimeError is null ? "MLPerf Client installed. Ready when you are." : "Runtime validation failed");
            installationMessage = null;
        }
        catch (OperationCanceledException) when (source.IsCancellationRequested)
        {
            installationMessage = "Installation cancelled. Retry when ready.";
            activity.Stage("Installation cancelled");
        }
        catch (Exception ex)
        {
            installationError = ex.Message;
            activity.Append($"Runtime installation failed: {ex.Message}", false);
            activity.Stage("Installation failed");
        }
        finally { EndOperation(); }
    }

    private async void BaseClick(object sender, RoutedEventArgs e) =>
        await RunSuite("Platform benchmark", BenchmarkPath.WindowsML);

    private async void IhvClick(object sender, RoutedEventArgs e) =>
        await RunSuite("IHV optimized path", BenchmarkPath.Ihv);

    private Task RunSuite(string title, BenchmarkPath path)
    {
        var configs = Suites.Candidates(catalog, path).ToArray();
        return Run(title, configs.Where(Matches).ToArray(), packagedGroups: configs.Select(config => config.Group).Distinct().ToArray());
    }

    private async void ProbeClick(object sender, RoutedEventArgs e)
    {
        if (!Confirm("Check device support for both benchmark paths, including configs not matched by Windows hardware detection?\n\n" +
            "The official CLI may download provider dependencies, but does not run inference or download model weights. " +
            "A supported device does not guarantee model memory fit.")) return;
        var candidates = Suites.Candidates(catalog, BenchmarkPath.WindowsML).Concat(Suites.Candidates(catalog, BenchmarkPath.Ihv));
        await Run("Windows Device Check", candidates.ToArray(), checkOnly: true);
    }

    private async void ConfigClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: ConfigRow row } || !Matches(row.Config)) return;
        var config = row.Config;
        var name = Path.ChangeExtension(config.Id, null)!.Replace("/", " - ");
        await Run(name, [config], autoSelect: false);
    }

    private async Task Run(string title, Config[] queue, bool checkOnly = false, bool autoSelect = true,
        IReadOnlyList<string>? packagedGroups = null)
    {
        if (!hardwareReady || operation is not null || runtimeError is not null || runtime is null || queue.Length == 0) return;
        using var source = new CancellationTokenSource();
        operation = source;
        started = DateTimeOffset.Now;
        activity = new Activity();
        activity.Stage(checkOnly ? "Preparing device check..." : "Preparing benchmark...");
        if (!checkOnly) Utilization.IsChecked = true;
        RefreshControls();
        var engine = new RunEngine(runtime, storage, activity);
        var deviceProgress = new Progress<IReadOnlyDictionary<string, Probe>>(updates =>
        {
            if (operation != source) return;
            foreach (var update in updates) probes[update.Key] = update.Value;
            RefreshWorkloads();
            FilterCatalog();
        });
        bool showResults = false;
        try
        {
            var entry = await Task.Run(() => engine.RunAsync(title, queue, adapters, checkOnly, autoSelect, source.Token,
                deviceProgress, packagedGroups));
            showResults = entry.HasResults;
            if (entry.Record.Error is { } error) Error(error);
        }
        catch (Exception ex)
        {
            activity.Stage("Could not run MLPerf Client");
            Error(ex.Message);
        }
        finally
        {
            LoadHistory(showResults);
            EndOperation();
        }
    }

    private void FilterChanged(object sender, RoutedEventArgs e) => FilterCatalog();

    private bool Matches(Config config) =>
        config.MatchesHost(silicon, probes.TryGetValue(config.Id, out var probe) ? probe : null);

    private void FilterCatalog()
    {
        if (!ready) return;
        string term = Search.Text.Trim();
        var items = catalog.Where(config => (Matching.IsChecked != true || Matches(config))
            && (Workload.SelectedIndex <= 0 || config.Workload == (string)Workload.SelectedItem)
            && (Category.SelectedIndex <= 0 || config.Category == (string)Category.SelectedItem)
            && $"{config.Id} {config.Title} {config.Model} {config.ApiTitle} {config.SiliconType}"
                .IndexOf(term, StringComparison.OrdinalIgnoreCase) >= 0).Select(DescribeConfig).ToArray();
        ConfigList.ItemsSource = items;
        CountText.Text = $"{items.Length} of {catalog.Count} configurations";
    }

    private ConfigRow DescribeConfig(Config config)
    {
        bool matches = Matches(config);
        string availability = config switch
        {
            { Packaged: false } => "Catalog only",
            _ when !matches => "No matching device",
            _ when config.InSuite(BenchmarkPath.WindowsML) => "Platform benchmark candidate",
            _ when config.InSuite(BenchmarkPath.Ihv) => "IHV candidate",
            _ => "Individual run only"
        };
        string details = config.ApiTitle;
        if (config.SiliconType.Length > 0) details = $"{config.SiliconType} | {details}";
        if (probes.TryGetValue(config.Id, out var probe))
        {
            details += probe.State == ProbeState.Supported
                ? $" | Verified: {string.Join(", ", probe.Devices.Select(device => device.Name))}"
                : $" | Device check: {probe.Diagnostic ?? probe.State.ToString()}";
        }
        return new(config, matches && hardwareReady && operation is null && runtimeError is null, availability, details);
    }

    private void ShowConfigClick(object sender, RoutedEventArgs e)
    {
        if (runtime is null || sender is not Button { DataContext: ConfigRow row }) return;
        var config = row.Config;
        Reveal(Path.Combine(runtime, config.Packaged ? config.Id : Path.Combine("catalog", config.Id)), file: true);
    }

    private void LoadHistory(bool showResults = false)
    {
        var history = new List<RunEntry>();
        var errors = new List<string>();
        try
        {
            var runs = Path.Combine(storage, "Runs");
            if (Directory.Exists(runs))
            {
                foreach (var directory in Directory.EnumerateDirectories(runs))
                {
                    try
                    {
                        if ((File.GetAttributes(directory) & FileAttributes.ReparsePoint) != 0) continue;
                        var record = RunRecord.Load(directory);
                        if (record.Status == "Running")
                        {
                            FileStream? entryLock = null;
                            try { entryLock = RunEngine.LockEntry(directory); }
                            catch (IOException ex) when ((ex.HResult & 0xffff) is 32 or 33) { }
                            if (entryLock is not null)
                            {
                                using (entryLock)
                                {
                                    record = RunRecord.Load(directory);
                                    if (record.Status == "Running")
                                    {
                                        record = record with { Status = "Interrupted" };
                                        record.Save(directory);
                                    }
                                }
                            }
                        }
                        history.Add(new(directory, record));
                    }
                    catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException)
                    {
                        errors.Add($"{Path.GetFileName(directory)}: {ex.Message}");
                    }
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException) { errors.Add(ex.Message); }
        History.ItemsSource = history.OrderByDescending(row => row.Record.Started).ToArray();
        if (showResults && history.Any(row => row.HasResults)) HistoryPanel.IsExpanded = true;
        HistoryMessage.Text = errors.Count == 0 ? history.Count == 0 ? "No saved runs yet." : "" :
            "Some run history could not be read:\n" + string.Join("\n", errors);
    }

    private void RunFilesClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: RunEntry entry }) Reveal(entry.Directory);
    }

    private void DeleteClick(object sender, RoutedEventArgs e)
    {
        if (sender is not Button { DataContext: RunEntry entry }) return;
        if (entry.Record.Status == "Running") { Error("An active run cannot be deleted."); return; }
        if (!Confirm($"Permanently delete {entry.Record.Title} and its result files and logs?\n\nThe cache and runtime are not removed.")) return;
        try
        {
            if (!string.Equals(Path.GetDirectoryName(Path.GetFullPath(entry.Directory)), Path.Combine(storage, "Runs"),
                    StringComparison.OrdinalIgnoreCase) || (File.GetAttributes(entry.Directory) & FileAttributes.ReparsePoint) != 0)
                throw new IOException("Refusing to delete a directory outside run history or a linked directory.");
            using (RunEngine.LockEntry(entry.Directory))
            {
                if (RunRecord.Load(entry.Directory).Status == "Running")
                    throw new IOException("An active run cannot be deleted.");
            }
            Directory.Delete(entry.Directory, recursive: true);
            LoadHistory();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidDataException) { Error(ex.Message); }
    }

    private void ResultsClick(object sender, RoutedEventArgs e)
    {
        if (sender is Button { DataContext: RunEntry entry })
            new ResultsWindow(entry, Reveal) { Owner = this, Icon = Icon }.ShowDialog();
    }

    private bool Confirm(string message) => MessageBox.Show(this, message, "MLPerf Runner",
        MessageBoxButton.YesNo, MessageBoxImage.Question, MessageBoxResult.No) == MessageBoxResult.Yes;

    private void Error(string message)
    {
        if (!closing) MessageBox.Show(this, message, "MLPerf Runner", MessageBoxButton.OK, MessageBoxImage.Error);
    }

    private void Reveal(string path, bool file = false)
    {
        try
        {
            if (file ? !File.Exists(path) : !Directory.Exists(path))
                throw new FileNotFoundException($"The path does not exist: {path}");
            var info = new ProcessStartInfo("explorer.exe") { UseShellExecute = false };
            if (file) info.Arguments = $"/select,\"{path}\"";
            else info.Arguments = Platform.Quote(path);
            using var explorer = Process.Start(info);
        }
        catch (Exception ex) when (ex is IOException or Win32Exception) { Error(ex.Message); }
    }

    private void MetricsChanged(object sender, RoutedEventArgs e)
    {
        if (!ready) return;
        if (Utilization.IsChecked == true)
        {
            metrics ??= new HostMetrics();
            lastMetrics = null;
            MetricsState.Text = "Sampling...";
            MetricTiles.ItemsSource = UtilizationTile.From(null);
            UtilizationPanel.Visibility = Visibility.Visible;
        }
        else
        {
            metrics?.Dispose();
            metrics = null;
            UtilizationPanel.Visibility = Visibility.Collapsed;
        }
        RenderFooter();
    }

    private void RenderFooter()
    {
        var progress = activity.Snapshot();
        StatusText.Text = operation?.IsCancellationRequested == true
            ? installing ? "Cancelling download..." : "Stopping..."
            : installing ? "Setting up MLPerf Client"
            : installationError is not null ? "MLPerf Client installation failed"
            : runtimeError is not null ? "MLPerf Client unavailable" : progress.Status;
        StatusDetail.Text = installing ? installationMessage ?? progress.Detail
            : installationError ?? (runtimeError is not null ? installationMessage ?? runtimeError : progress.Detail);
        StatusDetail.Visibility = StatusDetail.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        StatusIndicator.Fill = (Brush)FindResource(runtimeError is not null && !installing ? "SetupWarning" : "Accent");
        var now = DateTimeOffset.Now;
        var elapsed = started is DateTimeOffset time ? (now - time).ToString(@"hh\:mm\:ss") : "";
        ContextText.Text = progress.Context.Length > 0 ? progress.Context : "Platform \u00B7 WindowsML | IHV";
        ElapsedText.Text = elapsed;
        ElapsedPanel.Visibility = elapsed.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (!string.Equals(ConsoleText.Text, progress.Text, StringComparison.Ordinal))
        {
            bool follow = ConsoleText.VerticalOffset >= ConsoleText.ExtentHeight - ConsoleText.ViewportHeight - 2;
            ConsoleText.Text = progress.Text;
            if (follow) ConsoleText.ScrollToEnd();
        }
        double? fraction = installing ? installationFraction : progress.Fraction;
        Progress.Visibility = operation is not null && fraction.HasValue ? Visibility.Visible : Visibility.Collapsed;
        Progress.Value = Math.Min(1, Math.Max(0, fraction ?? 0));
        var pulse = operation is not null && !fraction.HasValue ? Visibility.Visible : Visibility.Collapsed;
        if (ProgressPulse.Visibility != pulse)
        {
            ProgressPulse.Visibility = pulse;
            var animation = pulse == Visibility.Visible && SystemParameters.ClientAreaAnimation
                ? new DoubleAnimation(0.65, 1, new Duration(TimeSpan.FromSeconds(2.5)))
                {
                    AutoReverse = true, RepeatBehavior = RepeatBehavior.Forever
                }
                : null;
            PulseFill.BeginAnimation(OpacityProperty, animation);
        }
        if (metrics is not null && (lastMetrics is null || now - lastMetrics >= TimeSpan.FromSeconds(1)))
        {
            MetricTiles.ItemsSource = UtilizationTile.From(metrics.Sample());
            MetricsState.Text = "Live \u00B7 System-wide";
            lastMetrics = now;
        }
    }

    private void StopClick(object sender, RoutedEventArgs e)
    {
        operation?.Cancel();
        StopButton.IsEnabled = false;
        if (installing)
        {
            installationMessage = "Cancelling download...";
        }
        RenderFooter();
    }

    private void EndOperation()
    {
        operation = null;
        started = null;
        lastMetrics = null;
        installing = false;
        RefreshControls();
        if (closing) Close();
    }

    private void WindowClosing(object? sender, CancelEventArgs e)
    {
        if (operation is not null)
        {
            closing = true;
            e.Cancel = true;
            StopClick(this, new RoutedEventArgs());
        }
        else
        {
            timer.Stop();
            metrics?.Dispose();
            metrics = null;
            try
            {
                new DisclosureState(HistoryPanel.IsExpanded, AdvancedPanel.IsExpanded)
                    .Save(Path.Combine(storage, "ui-state.json"));
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                MessageBox.Show(this, $"Could not save section preferences: {ex.Message}", "MLPerf Runner",
                    MessageBoxButton.OK, MessageBoxImage.Warning);
            }
        }
    }
}
