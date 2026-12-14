import BenchmarkCore
import SwiftUI

struct ResultsView: View {
    let record: RunRecord
    let reveal: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [ConfigResults]?
    @State private var expandedDetails: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Benchmark results").font(.system(size: 24, weight: .semibold, design: .rounded))
                    Text("\(record.title) · \(record.started.formatted())").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show files") { reveal(record.directory) }
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Original MLPerf metrics. Completion does not imply verified results; no combined score is calculated.")
                        .font(.callout).foregroundStyle(.secondary)
                    if let entries {
                        if entries.isEmpty {
                            Text("No configurations were recorded for this run. Use Show files to inspect its output.")
                        }
                        ForEach(entries) { entry in
                            resultCard(entry)
                        }
                    } else {
                        ProgressView("Reading saved results...")
                            .frame(maxWidth: .infinity).padding(40)
                    }
                }
                .padding(24)
            }
        }
        .frame(width: 820, height: 660)
        .preferredColorScheme(.light)
        .task {
            let directory = record.directory
            let configIDs = record.configID.split(separator: "\n").map(String.init)
            entries = await Task.detached {
                ConfigResults.load(directory: directory, configIDs: configIDs)
            }.value
        }
    }

    private func resultCard(_ entry: ConfigResults) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let result = entry.results {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(result.model).font(.headline).textSelection(.enabled)
                        Text("\(result.workload) · \(result.provider ?? "Provider not reported")")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 5) {
                        Label(result.success ? "Benchmark succeeded" : "Benchmark failed",
                              systemImage: result.success ? "checkmark.circle" : "exclamationmark.triangle")
                            .foregroundStyle(result.success ? Color.accentColor : .orange)
                        Text(result.verified.map { $0 ? "Results verified" : "Results not verified" }
                             ?? "Verification not reported")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                }
                if let error = result.errorMessage, !error.isEmpty {
                    Text(error).font(.callout).foregroundStyle(.orange).textSelection(.enabled)
                }
                if !result.summary.isEmpty {
                    metricRows(result.summary)
                } else if result.workload == "Agentic", !result.categories.isEmpty {
                    Text("Metrics are reported per agent category below; no overall result was reported.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("No summary metrics were reported. Inspect details or the original result file.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                DisclosureGroup(isExpanded: detailsBinding(for: entry.id)) {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(result.categories) { category in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(category.name).font(.subheadline.bold())
                                if category.metrics.isEmpty {
                                    Text("No metrics reported.").foregroundStyle(.secondary)
                                } else {
                                    metricRows(category.metrics)
                                }
                            }
                        }
                        if !result.imageDetails.isEmpty { metricRows(result.imageDetails) }
                        Divider()
                        metadata("Scenario", result.scenario)
                        metadata("Duration", result.duration ?? "Not reported")
                        metadata("Iterations / warmup", "\(result.iterations.map(String.init) ?? "Not reported") / \(result.warmup.map(String.init) ?? "Not reported")")
                        metadata("Recorded CPU", result.cpu ?? "Not reported")
                        if let memory = result.memoryBytes {
                            metadata("Recorded memory", "\((memory / 1_073_741_824).formatted(.number.precision(.fractionLength(0...1)))) GB")
                        }
                        metadata("Client build", result.build ?? "Not reported")
                        metadata("Config", entry.configID)
                    }
                    .padding(.top, 12)
                } label: {
                    Text("Details & categories")
                        .clickableDisclosureHeader(isExpanded: detailsBinding(for: entry.id))
                }
                .font(.callout)
                finderLink(entry.file, title: entry.file.deletingLastPathComponent().lastPathComponent + "/results.json")
            } else {
                Label("Results unavailable", systemImage: "exclamationmark.triangle")
                    .font(.headline).foregroundStyle(.orange)
                Text(entry.configID).font(.callout).textSelection(.enabled)
                Text(entry.error ?? "No result file was loaded.")
                    .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                finderLink(entry.file.deletingLastPathComponent(), title: entry.file.deletingLastPathComponent().lastPathComponent + "/")
            }
        }
        .padding(20)
        .background(.white, in: RoundedRectangle(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).stroke(.primary.opacity(0.07), lineWidth: 1))
    }

    private func finderLink(_ url: URL, title: String) -> some View {
        Button(title) { reveal(url) }
            .buttonStyle(.plain).font(.caption).foregroundStyle(.tint)
            .help("Show in Finder: \(url.path)")
            .accessibilityLabel("Show \(title) in Finder")
    }

    private func detailsBinding(for id: String) -> Binding<Bool> {
        Binding(
            get: { expandedDetails.contains(id) },
            set: { expanded in
                if expanded { expandedDetails.insert(id) }
                else { expandedDetails.remove(id) }
            }
        )
    }

    private func metricRows(_ metrics: [ResultMetric]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
            ForEach(metrics) { metric in
                GridRow {
                    Text(metric.name).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("\(metric.value.formatted(.number.precision(.fractionLength(0...3)))) \(metric.unit)")
                        .monospacedDigit().textSelection(.enabled)
                }
            }
        }
        .font(.system(size: 12))
    }

    private func metadata(_ name: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(name).foregroundStyle(.secondary).frame(width: 150, alignment: .leading)
            Text(value).textSelection(.enabled)
        }
        .font(.caption)
    }
}
