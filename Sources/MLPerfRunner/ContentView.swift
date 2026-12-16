import AppKit
import BenchmarkCore
import SwiftUI

private let ink = Color(red: 0.13, green: 0.19, blue: 0.17)
private let accent = Color(red: 0.19, green: 0.39, blue: 0.31)
private let meterTrack = accent.opacity(0.19)
private let canvas = Color(red: 0.97, green: 0.97, blue: 0.95)

struct ContentView: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var advanced = false
    @State private var historyExpanded = false
    @State private var selectedResults: RunRecord?
    @State private var confirmDelete = false
    @State private var recordToDelete: RunRecord?
    @State private var onlyMatching = true
    @State private var search = ""
    @State private var category = "All"
    @State private var workload = "All"
    @State private var confirmProbe = false
    @State private var confirmConfig = false
    @State private var configToRun: BenchmarkConfig?
    @State private var activityExpanded = false
    @State private var footerHeight: CGFloat = 0

    private var filtered: [BenchmarkConfig] {
        model.configs.filter { config in
            (!onlyMatching || (config.hardwareMismatch(model.hardware) == nil && model.probes[config.id] != .unsupported))
                && (category == "All" || config.category == category)
                && (workload == "All" || config.workload == workload)
                && (search.isEmpty || "\(config.id) \(config.comment) \(config.models.joined())"
                    .localizedCaseInsensitiveContains(search))
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                hardwareCard
                if let error = model.setupError { setupCard(error) }
                baseBenchmark
                history
                advancedConfigs
            }
            .padding(32)
            .frame(maxWidth: 1000, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaPadding(.bottom, footerHeight)
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                if model.metricsExpanded { metricsPanel }
                bottomBar
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                footerHeight = $0
            }
        }
        .background(canvas)
        .foregroundStyle(ink)
        .tint(accent)
        .frame(minWidth: 800, minHeight: 700)
        .preferredColorScheme(.light)
        .sheet(item: $selectedResults) { record in
            ResultsView(record: record, reveal: model.reveal)
                .tint(accent).foregroundStyle(ink).background(canvas)
        }
        .alert("MLPerf Runner", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("Delete this run and its files?", isPresented: $confirmDelete, presenting: recordToDelete) { record in
            Button("Delete run", role: .destructive) {
                model.deleteRun(record)
            }
        } message: { record in
            Text("Permanently deletes \(record.title) from \(record.started.formatted()), including its result files and logs. Cached models and the installed runtime are not removed.")
        }
        .confirmationDialog("Run this configuration?", isPresented: $confirmConfig, presenting: configToRun) { config in
            Button("Download as needed and run config") {
                model.start(.benchmark, config: config)
            }
        } message: { config in
            Text("\(config.modelTitle) · \(config.workload) · \(config.providerTitle)\n\(config.id)\n\nRuns only this original release config with base prompts, using the shared cache. Downloads can be many gigabytes and the model may not fit in memory. Review the upstream licenses first. Agentic workloads can execute generated Python through the client's tools.")
        }
        .confirmationDialog("Check device support for the base suite?", isPresented: $confirmProbe, titleVisibility: .visible) {
            Button("Download dependencies and check") {
                model.start(.enumerate)
            }
        } message: {
            Text("Checks each included config with MLPerf Client's device enumeration. This may download provider dependencies, but does not run inference or download model weights. A supported device does not guarantee that each model will fit in memory.")
        }
    }

    private var header: some View {
        HStack(spacing: 11) {
            Image(nsImage: Branding.icon).resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text("MLPerf Runner").font(.system(size: 16, weight: .semibold))
                Text("CLIENT 2.5 · MAC PROTOTYPE")
                    .font(.system(size: 9, weight: .medium)).tracking(1.4).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.top, 8)
    }

    private var hardwareCard: some View {
        HStack(spacing: 18) {
            Image(systemName: "laptopcomputer")
                .font(.system(size: 35, weight: .ultraLight))
                .frame(width: 60, height: 60)
                .background(canvas, in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(model.hardware.chip).font(.system(size: 17, weight: .semibold))
                    Spacer()
                    Label("Detected on this Mac", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .medium)).foregroundStyle(accent)
                }
                Text("\(model.hardware.memoryGB) GB memory   ·   \(model.hardware.os)   ·   \(model.hardware.architecture)")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                Text("\(model.hardware.gpu ?? "No Metal GPU detected") · MLX")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
        .padding(20).card()
    }

    private var baseBenchmark: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Platform benchmark").font(.system(size: 19, weight: .semibold))
                    Text("All standard Mac MLX workloads. No model selection needed.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer()
                Text("BASE PROMPTS").font(.system(size: 9, weight: .bold)).tracking(0.9)
                    .foregroundStyle(accent).padding(.horizontal, 10).padding(.vertical, 6)
                    .background(accent.opacity(0.08), in: Capsule())
            }
            Divider()
            if model.runConfigs.isEmpty {
                Text("No base configurations are ready. Install the runtime on an Apple-silicon Mac.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("MODELS INCLUDED").font(.system(size: 9, weight: .semibold)).tracking(1.4).foregroundStyle(.secondary)
                ForEach(model.modelsIncluded, id: \.self) { title in
                    HStack(spacing: 12) {
                        Image(systemName: title.hasPrefix("FLUX") ? "photo" : "text.bubble")
                            .font(.system(size: 16, weight: .light)).foregroundStyle(accent).frame(width: 20)
                        Text(title).font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text(model.runConfigs.filter { $0.modelTitle == title }.map(\.workload).sorted().joined(separator: " + "))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            Divider()
            HStack(spacing: 14) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.down.circle")
                    Text("\(model.runConfigs.count) configs run sequentially · Downloads as needed · Reuses cache")
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer(minLength: 10)
                Button {
                    model.start(.benchmark)
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "play.fill").font(.system(size: 10))
                        Text("Run platform benchmark").font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).disabled(!model.canRun)
            }
        }
        .padding(22).card()
    }

    private var advancedConfigs: some View {
        DisclosureGroup(isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Run an individual hardware-matching config included in the release, or browse the full 2.5 catalog. Individual runs use base prompts and do not change the base suite. Hardware matching is not a model memory-fit guarantee.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                HStack {
                    Text("Optional provider device check. Does not guarantee model memory fit.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Check device") { confirmProbe = true }.disabled(!model.canCheck)
                }
                HStack {
                    TextField("Search model, provider or config", text: $search)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Matching this Mac", isOn: $onlyMatching).toggleStyle(.switch).controlSize(.small)
                }
                HStack {
                    Picker("Workload", selection: $workload) {
                        ForEach(["All", "Language", "Agentic", "Image generation", "Vision + language"], id: \.self) { Text($0) }
                    }
                    Picker("Category", selection: $category) {
                        ForEach(["All", "Standard", "Extended", "Experimental"], id: \.self) { Text($0) }
                    }
                }
                HStack {
                    Text("\(filtered.count) of \(model.configs.count) configurations")
                    Spacer()
                    Text("\(model.matchingCount) hardware matches")
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { config in configRow(config) }
                        if filtered.isEmpty {
                            Text("No configurations match these filters.")
                                .font(.callout).foregroundStyle(.secondary).padding(24)
                        }
                    }
                }
                .frame(height: 285)
                .background(.white, in: RoundedRectangle(cornerRadius: 8))
                Divider()
                DisclosureGroup(isExpanded: $activityExpanded) {
                    console.padding(.top, 12)
                } label: {
                    Text("Activity & command").clickableDisclosureHeader(isExpanded: $activityExpanded)
                }
                .font(.system(size: 12))
            }
            .padding(.top, 16)
        } label: {
            HStack {
                Image(systemName: "slider.horizontal.3").padding(.trailing, 4)
                Text("Advanced").fontWeight(.medium)
                Spacer()
                Text("\(model.configs.count) configs · Activity").font(.caption).foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .clickableDisclosureHeader(isExpanded: $advanced)
        }
        .padding(17)
        .background(ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func configRow(_ config: BenchmarkConfig) -> some View {
        let included = model.runConfigs.contains { $0.id == config.id }
        let match = config.hardwareMismatch(model.hardware) == nil
        let unsupported = model.probes[config.id] == .unsupported
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: included ? "checkmark.circle.fill" : "doc.text")
                .foregroundStyle(included ? accent : .secondary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(config.comment).font(.system(size: 11, weight: .medium))
                Text(config.id).font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                Text(model.reason(for: config)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 6) {
                Text(!match ? "Unavailable" : unsupported ? "Unsupported" : included ? "In base run" : "Not in base run")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(included && !unsupported ? accent : .secondary)
                if config.isPackaged {
                    Button("Run config") {
                        configToRun = config
                        confirmConfig = true
                    }
                    .controlSize(.small).disabled(!model.canRun(config))
                }
                Button("Show config") {
                    model.reveal(model.root.appendingPathComponent(config.isPackaged ? config.id : "catalog/\(config.id)"))
                }
                .buttonStyle(.plain).font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(included ? accent.opacity(0.04) : .clear)
        .overlay(alignment: .bottom) { Divider() }
    }

    private func setupCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Install MLPerf Client", systemImage: "arrow.down.circle").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Downloads the official pinned GitHub release and config catalog, verifies them, and installs them for all builds. No model weights are downloaded.")
                .font(.caption).foregroundStyle(.secondary)
            if model.isInstalling {
                ProgressView(value: model.installationFraction)
                Text(model.installationMessage).font(.caption)
            } else if !model.installationMessage.isEmpty {
                Text(model.installationMessage).font(.caption)
            }
            if let error = model.installationError {
                Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            if !model.usesSharedRuntime {
                Text("A custom runtime path is configured. Install it separately or remove the override to use the shared installer.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if model.isInstalling {
                    Button("Cancel download") { model.cancelInstallation() }
                } else {
                    Button(model.installationError == nil ? "Download MLPerf Client" : "Retry download") {
                        model.installRuntime()
                    }
                    .buttonStyle(.borderedProminent).disabled(!model.canInstall)
                }
                Spacer()
                Button("Show runtime folder") { model.reveal(model.root.deletingLastPathComponent()) }
                Button("Reload") { model.reloadCatalog() }.disabled(model.isInstalling)
            }
        }
        .padding(18).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var bottomBar: some View {
        let context = model.progressContext ?? "Platform · MLX · \(model.runConfigs.count) configs"
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(accent).frame(width: 6, height: 6)
                        Text(model.status).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            .help(model.status)
                        if model.progressWarning != nil {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .font(.system(size: 10))
                                .accessibilityLabel("Some progress details are unavailable; see Advanced.")
                                .help("Some progress details are unavailable; see Advanced.")
                        }
                    }
                    if let detail = model.progressDetail {
                        Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            .help(detail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(context).multilineTextAlignment(.trailing).lineLimit(2)
                        .help(context)
                    if let start = model.runStartedAt {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let elapsed = start.duration(to: .now).formatted(.time(pattern: .hourMinuteSecond))
                            Label(elapsed, systemImage: "clock")
                                .monospacedDigit()
                                .accessibilityLabel("Elapsed time")
                                .accessibilityValue(elapsed)
                        }
                    }
                }
                .font(.system(size: 10)).foregroundStyle(.secondary)
                .frame(width: 132, alignment: .trailing)
                Button {
                    model.metricsExpanded.toggle()
                } label: {
                    Label("System utilization", systemImage: model.metricsExpanded ? "chevron.down" : "chevron.up")
                }
                .accessibilityLabel(model.metricsExpanded ? "Hide system utilization" : "Show system utilization")
                if model.isRunning {
                    Button { model.stop() } label: {
                        Text(model.isStopping ? "Stopping..." : "Stop").frame(minWidth: 58)
                    }
                    .disabled(model.isStopping)
                }
            }
            .padding(.horizontal, 30)
            .frame(height: 44)
            edgeProgress
        }
        .background(.white)
        .overlay(alignment: .top) { Divider() }
    }

    private var edgeProgress: some View {
        let fraction = model.progressFraction
        return GeometryReader { geometry in
            if model.isRunning {
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Rectangle().fill(meterTrack)
                    if let fraction {
                        Rectangle().fill(accent).frame(width: width * fraction)
                    } else {
                        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: reduceMotion)) { timeline in
                            let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 5) / 5
                            let opacity = reduceMotion ? 1 : 0.86 - 0.14 * cos(2 * .pi * phase)
                            LinearGradient(
                                colors: [.clear, accent.opacity(opacity), accent.opacity(opacity), .clear],
                                startPoint: .leading, endPoint: .trailing
                            )
                        }
                    }
                }
            }
        }
        .frame(height: 5)
        .clipped()
        .accessibilityRepresentation {
            if model.isRunning {
                ProgressView(value: fraction)
                    .accessibilityLabel(fraction == nil ? "Run in progress" : "File progress")
            }
        }
    }

    private var metricsPanel: some View {
        let host = model.utilization
        let noSample = host == nil ? "Sampling..." : "Unavailable"
        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text("System utilization").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(host == nil ? "Sampling..." : "Live · System-wide")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                utilizationMeter("CPU", fraction: host?.cpuBusyPercent.map { $0 / 100 }, detail: "Busy", missing: noSample)
                    .help("System-wide CPU time spent busy across all cores.")
                utilizationMeter(
                    "RAM used", fraction: host?.memory?.usedFraction,
                    detail: host?.memory.map(availableMemoryLabel) ?? noSample, missing: noSample
                )
                .help("Estimated RAM used is total minus available physical memory. Available includes inactive pages.")
                utilizationMeter("GPU", fraction: host?.gpuBusyPercent.map { $0 / 100 }, detail: "Active", missing: noSample)
                    .help("System-wide activity of the busiest GPU that reports utilization.")
                utilizationMeter("ANE", fraction: nil, detail: "Neural engine")
                    .help("Apple Neural Engine utilization is not available through a supported system-wide counter.")
                let battery = host?.power?.battery
                utilizationMeter(
                    battery == nil ? "Power" : "Battery",
                    fraction: battery?.chargeFraction,
                    detail: "Charge", missing: noSample, icon: battery == nil ? "bolt" : nil,
                    powerSource: host?.power?.source
                )
                .help("Current power source and battery charge, when available.")
            }
        }
        .padding(.horizontal, 30)
        .padding(.vertical, 10)
        .background(.white)
        .overlay(alignment: .top) { Divider() }
    }

    private func utilizationMeter(
        _ title: String, fraction: Double?, detail: String, missing: String = "Unavailable",
        icon: String? = nil, powerSource: HostMetrics.Power.Source? = nil
    ) -> some View {
        let percentage = fraction?.formatted(.percent.precision(.fractionLength(0)))
        let reading = percentage.map { "\($0), \(detail)" } ?? missing
        return HStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(
                    fraction == nil ? accent.opacity(0.12) : meterTrack,
                    style: StrokeStyle(lineWidth: 4, dash: fraction == nil ? [2, 3] : [])
                )
                if let fraction, fraction > 0 {
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .padding(2)
                }
                if let icon {
                    Image(systemName: icon).font(.system(size: 14))
                        .foregroundStyle(.secondary)
                } else {
                    Text(percentage ?? "—")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(fraction == nil ? Color.secondary : ink)
                }
            }
            .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(fraction == nil && powerSource == nil ? Color.secondary : ink)
                if let powerSource {
                    powerBadge(powerSource)
                } else {
                    Text(fraction == nil ? missing : detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 70)
        .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(powerSource.map { icon == nil ? "\(powerLabel($0)), \(reading)" : powerLabel($0) } ?? reading)
    }

    private func availableMemoryLabel(_ memory: HostMetrics.Memory) -> String {
        let bytesPerGiB = 1_073_741_824.0
        let available = (Double(memory.availableBytes) / bytesPerGiB).formatted(.number.precision(.fractionLength(1)))
        return "\(available) GiB available"
    }

    private func powerLabel(_ power: HostMetrics.Power.Source) -> String {
        switch power {
        case .ac: "AC power"
        case .battery: "On battery"
        case .ups: "On UPS"
        }
    }

    private func powerBadge(_ source: HostMetrics.Power.Source) -> some View {
        HStack(spacing: 3) {
            if source == .ac { Image(systemName: "bolt.fill") }
            Text(powerLabel(source)).lineLimit(1).minimumScaleFactor(0.9)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(source == .ac ? Color.white : ink)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(source == .ac ? accent : accent.opacity(0.1), in: Capsule())
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let warning = model.progressWarning {
                Text(warning).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
            }
            HStack {
                Text("ACTIVITY").font(.system(size: 10, weight: .semibold)).tracking(1.5)
                Spacer()
                if let record = model.records.first(where: { $0.id == model.activeRecordID }) {
                    Button("Open output folder") { model.reveal(record.directory) }
                        .font(.caption).buttonStyle(.plain).foregroundStyle(accent)
                }
            }
            Text(model.commandText).font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView([.vertical, .horizontal]) {
                Text(model.console.isEmpty ? "Waiting for MLPerf Client output..." : model.console)
                    .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .frame(height: 220)
            .background(ink.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            Text("Live tail shown above. The full log and raw MLPerf results stay on this Mac.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
    }

    private var history: some View {
        DisclosureGroup(isExpanded: $historyExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                if model.records.isEmpty {
                    Text("Benchmark runs and device checks will appear here.")
                        .font(.system(size: 12)).foregroundStyle(.secondary).padding(.vertical, 12)
                }
                ForEach(model.records) { record in
                    HStack(spacing: 14) {
                        Image(systemName: record.mode == "enumerate" ? "cpu" : "waveform.path")
                            .font(.title3).foregroundStyle(accent)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(record.title).font(.system(size: 13, weight: .semibold))
                            Text("\(record.mode == "enumerate" ? "Device check" : "Benchmark") · \(record.started.formatted())")
                                .font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(record.status).font(.system(size: 11))
                        Button {
                            if record.mode == "benchmark", record.status == "Completed" {
                                selectedResults = record
                            } else {
                                model.reveal(record.directory)
                            }
                        } label: {
                            Text(record.mode == "benchmark" && record.status == "Completed" ? "View results" : "Show files")
                                .frame(width: 80)
                        }
                        .font(.system(size: 11)).controlSize(.small)
                        Button("Delete", role: .destructive) {
                            recordToDelete = record
                            confirmDelete = true
                        }
                        .font(.system(size: 11)).controlSize(.small)
                        .disabled(!model.canDelete(record))
                    }
                    .padding(16).card()
                }
            }
            .padding(.top, 12)
        } label: {
            HStack {
                Image(systemName: "clock.arrow.circlepath").padding(.trailing, 4)
                Text("Run history").fontWeight(.medium)
                Spacer()
                Text("\(model.records.count) runs").font(.caption).foregroundStyle(.secondary)
            }
            .font(.system(size: 12))
            .clickableDisclosureHeader(isExpanded: $historyExpanded)
        }
        .padding(17)
        .background(ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension View {
    func clickableDisclosureHeader(isExpanded: Binding<Bool>) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { isExpanded.wrappedValue.toggle() }
    }
}

private extension View {
    func card() -> some View {
        background(.white, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(ink.opacity(0.07), lineWidth: 1))
    }
}
