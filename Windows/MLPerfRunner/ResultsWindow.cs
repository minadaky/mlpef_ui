using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Media;

namespace MLPerfRunner;

internal sealed class ResultsWindow : Window
{
    private readonly RunEntry entry;
    private readonly Action<string, bool> reveal;
    private readonly StackPanel cards = new() { Margin = new Thickness(16) };
    private readonly Brush muted, accent;
    private static readonly Brush Warning = new SolidColorBrush(Color.FromRgb(151, 77, 12));

    public ResultsWindow(RunEntry entry, Action<string, bool> reveal)
    {
        this.entry = entry;
        this.reveal = reveal;
        Title = "Benchmark results";
        Width = 820;
        Height = 660;
        MinWidth = 500;
        MinHeight = 350;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        ShowInTaskbar = false;
        Background = (Brush)FindResource("Canvas");
        Foreground = (Brush)FindResource("Ink");
        muted = (Brush)FindResource("Muted");
        accent = (Brush)FindResource("Accent");

        var layout = new DockPanel();
        var header = new DockPanel { Margin = new Thickness(20, 16, 20, 16) };
        var done = new Button { Content = "Done", IsCancel = true, Margin = new Thickness(8, 0, 0, 0) };
        var files = new Button { Content = "Show files" };
        files.Click += (_, _) => reveal(entry.Directory, false);
        foreach (var button in new[] { done, files })
        {
            button.VerticalAlignment = VerticalAlignment.Top;
            DockPanel.SetDock(button, Dock.Right);
            header.Children.Add(button);
        }
        var titles = new StackPanel { Margin = new Thickness(0, 0, 12, 0) };
        titles.Children.Add(Text("Benchmark results", 24, bold: true));
        titles.Children.Add(Text($"{entry.Record.Title} \u00B7 {entry.Record.Started:g}", 12, muted));
        header.Children.Add(titles);
        var divider = new Border { Child = header, BorderBrush = (Brush)FindResource("MeterDivider"),
            BorderThickness = new Thickness(0, 0, 0, 1) };
        DockPanel.SetDock(divider, Dock.Top);
        layout.Children.Add(divider);
        layout.Children.Add(new ScrollViewer { Content = cards, VerticalScrollBarVisibility = ScrollBarVisibility.Auto });
        cards.Children.Add(Text("Reading saved results...", 12, muted));
        Content = layout;
        Loaded += ReadResults;
    }

    private async void ReadResults(object sender, RoutedEventArgs e)
    {
        Loaded -= ReadResults;
        var results = await Task.Run(() => Results.Load(entry));
        if (!IsLoaded) return;
        cards.Children.Clear();
        cards.Children.Add(Text("Original MLPerf metrics \u00B7 No combined score", 12, muted));
        if (entry.Record.Error is { Length: > 0 } error) cards.Children.Add(Text(error, 13, Warning));
        foreach (var skipped in entry.Record.Skipped) cards.Children.Add(Text(skipped, 12, muted));
        if (results.Length == 0) cards.Children.Add(Text("No configurations were recorded. Use Show files to inspect the output.", 13));
        foreach (var saved in results)
            cards.Children.Add(new Border
            {
                Style = (Style)FindResource("Card"), Padding = new Thickness(14),
                Margin = new Thickness(0, 7, 0, 3), Child = CreateCard(saved)
            });
    }

    private StackPanel CreateCard(SavedResult saved)
    {
        var body = new StackPanel();
        var directory = Path.GetDirectoryName(saved.File)!;
        if (saved.Result is not { } result)
        {
            body.Children.Add(Text("Results unavailable", 15, Warning, bold: true));
            body.Children.Add(Text(saved.ConfigId, 13));
            body.Children.Add(Text(saved.Error ?? "No result file was loaded.", 13, muted));
            body.Children.Add(FileLink(directory, $"{Path.GetFileName(directory)}/", false));
            return body;
        }

        var top = new DockPanel();
        var status = Text(result.Success ? "\u2713 Benchmark succeeded" : "\u26A0 Benchmark failed",
            12, result.Success ? accent : Warning);
        status.Margin = new Thickness(10, 0, 0, 0);
        DockPanel.SetDock(status, Dock.Right);
        top.Children.Add(status);
        var title = new StackPanel();
        title.Children.Add(Text(result.Model, 15, bold: true));
        title.Children.Add(Text($"{result.Workload} \u00B7 {result.Provider}", 12, muted));
        top.Children.Add(title);
        body.Children.Add(top);
        if (result.Error is { Length: > 0 } error) body.Children.Add(Text(error, 13, Warning));
        if (result.Summary.Count > 0) body.Children.Add(MetricRows(result.Summary));
        else if (result.ShowCategoriesInline)
        {
            body.Children.Add(Text("Per-category metrics; no overall result reported.", 12, muted));
            AddCategories(body, result.Categories);
        }
        else body.Children.Add(Text("No summary metrics reported. Inspect details or the result file.", 12, muted));

        var details = new StackPanel { Margin = new Thickness(0, 8, 0, 0) };
        if (!result.ShowCategoriesInline) AddCategories(details, result.Categories);
        if (result.ImageDetails.Count > 0) details.Children.Add(MetricRows(result.ImageDetails));
        details.Children.Add(new Separator());
        var metadata = result.Metadata.Concat(saved.Device is { Length: > 0 } device
            ? new[] { new ResultMetric("Device", device) } : []).Append(new("Config", saved.ConfigId));
        details.Children.Add(MetricRows(metadata, metadataLayout: true));
        body.Children.Add(new Expander
        {
            Header = result.ShowCategoriesInline ? "Run details" : "Details & categories",
            Content = details, Margin = new Thickness(0, 6, 0, 3)
        });
        body.Children.Add(FileLink(saved.File, $"{Path.GetFileName(directory)}/results.json", true));
        return body;
    }

    private void AddCategories(Panel panel, IEnumerable<ResultCategory> categories)
    {
        foreach (var category in categories)
        {
            panel.Children.Add(Text(category.Name, 13, bold: true));
            panel.Children.Add(category.Metrics.Count > 0
                ? (FrameworkElement)MetricRows(category.Metrics) : Text("No metrics reported.", 12, muted));
        }
    }

    private Grid MetricRows(IEnumerable<ResultMetric> metrics, bool metadataLayout = false)
    {
        var grid = new Grid { Margin = new Thickness(0, 4, 0, 2) };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = metadataLayout ? new GridLength(150) : new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = metadataLayout ? new GridLength(1, GridUnitType.Star) : GridLength.Auto });
        foreach (var metric in metrics)
        {
            int row = grid.RowDefinitions.Count;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var name = Text(metric.Name, 12, muted);
            name.Margin = new Thickness(0, 0, 20, 4);
            var value = Text(metric.Value, 12);
            if (!metadataLayout) value.FontFamily = new FontFamily("Consolas");
            Grid.SetRow(name, row);
            Grid.SetRow(value, row);
            Grid.SetColumn(value, 1);
            grid.Children.Add(name);
            grid.Children.Add(value);
        }
        return grid;
    }

    private TextBlock FileLink(string path, string caption, bool file)
    {
        var link = new Hyperlink(new Run(caption))
        {
            Foreground = accent, ToolTip = path
        };
        AutomationProperties.SetName(link, $"Show {caption} in File Explorer");
        link.Click += (_, _) => reveal(path, file);
        return new TextBlock(link) { FontSize = 12, Margin = new Thickness(0, 4, 0, 0) };
    }

    private static TextBlock Text(string text, double size, Brush? brush = null, bool bold = false)
    {
        var label = new TextBlock
        {
            Text = text, FontSize = size, FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
            Margin = new Thickness(0, 0, 0, 4)
        };
        if (brush is not null) label.Foreground = brush;
        return label;
    }
}
