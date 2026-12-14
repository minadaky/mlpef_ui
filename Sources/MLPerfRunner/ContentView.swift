import AppKit
import BenchmarkCore
import SwiftUI

private let ink = Color(red: 0.13, green: 0.19, blue: 0.17)
private let accent = Color(red: 0.19, green: 0.39, blue: 0.31)
private let canvas = Color(red: 0.97, green: 0.97, blue: 0.95)

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var advanced = false
    @State private var historyExpanded = false
    @State private var onlyMatching = true
    @State private var search = ""
    @State private var category = "All"
    @State private var workload = "All"
    @State private var confirmRun = false
    @State private var confirmProbe = false
    @State private var activityExpanded = false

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
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    header
                    hardwareCard
                    if let error = model.setupError { setupCard(error) }
                    baseBenchmark
                    advancedConfigs
                    history
                }
                .padding(32)
                .frame(maxWidth: 1000, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            bottomBar
        }
        .background(canvas)
        .foregroundStyle(ink)
        .tint(accent)
        .frame(minWidth: 800, minHeight: 700)
        .preferredColorScheme(.light)
        .alert("MLPerf Runner", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("OK") { model.error = nil }
        } message: { Text(model.error ?? "") }
        .confirmationDialog("Run the base benchmark?", isPresented: $confirmRun, titleVisibility: .visible) {
            Button("Download as needed and run") {
                model.start(.benchmark)
            }
        } message: {
            Text("Runs \(model.runConfigs.count) standard MLX configs with base prompts, one after another. Only their required models and dependencies are downloaded; this can still be many gigabytes. Review the upstream licenses before continuing. Agentic workloads can execute generated Python through the client's tools.")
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
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 11) {
                Image(nsImage: Branding.icon).resizable().frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("MLPerf Runner").font(.system(size: 16, weight: .semibold))
                    Text("CLIENT 2.5 · MAC PROTOTYPE")
                        .font(.system(size: 9, weight: .medium)).tracking(1.4).foregroundStyle(.secondary)
                }
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(model.setupError == nil ? accent : .orange).frame(width: 6, height: 6)
                    Text(model.setupError == nil ? "Client installed" : "Setup required")
                        .font(.system(size: 11))
                }
                .padding(.horizontal, 12).padding(.vertical, 7).background(.white, in: Capsule())
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Your Mac. One benchmark.")
                    .font(.system(size: 32, weight: .semibold, design: .rounded)).tracking(-0.9)
                Text("The base MLPerf suite, ready for your hardware.")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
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
                    Text("Base benchmark").font(.system(size: 19, weight: .semibold))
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
            HStack(spacing: 7) {
                Image(systemName: "arrow.down.circle")
                Text("\(model.runConfigs.count) configs run sequentially · Downloads only what's needed · Reuses cached files")
            }
            .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(22).card()
    }

    private var advancedConfigs: some View {
        DisclosureGroup(isExpanded: $advanced) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Browse the full 2.5 catalog without changing the base run. Extended, experimental, and alternative-backend configs are not included. Hardware matching is not a model memory-fit guarantee.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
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
                DisclosureGroup("Activity & command", isExpanded: $activityExpanded) {
                    console.padding(.top, 12)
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
            Label("Install the independent runtime", systemImage: "arrow.down.circle").font(.headline)
            Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("python3 scripts/setup-runtime.py --platform macos")
                .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
            HStack {
                Text("Run from the repository, then reload. Setup does not download model weights.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Reload") { model.reloadCatalog() }
            }
        }
        .padding(18).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if model.isRunning { ProgressView().controlSize(.mini) }
                    else { Circle().fill(accent).frame(width: 6, height: 6) }
                    Text(model.status).font(.system(size: 12, weight: .medium)).lineLimit(2)
                }
                if let detail = model.progressDetail {
                    Text(detail).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(2)
                }
                Text(model.progressContext ?? "Base suite · MLX · \(model.runConfigs.count) configs")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
                if model.isRunning, let fraction = model.progressFraction {
                    ProgressView(value: fraction).frame(maxWidth: 420)
                        .accessibilityLabel("File progress")
                }
                if model.progressWarning != nil {
                    Text("Some progress details are unavailable; see Advanced.")
                        .font(.system(size: 10)).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 10)
            if model.isRunning {
                Button(model.isStopping ? "Stopping..." : "Stop") { model.stop() }
                    .disabled(model.isStopping)
            } else {
                Button("View licenses") { model.reveal(model.root.appendingPathComponent("EULA")) }
                    .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.secondary)
                Button("Check device") { confirmProbe = true }.disabled(!model.canCheck)
                Button {
                    confirmRun = true
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "play.fill").font(.system(size: 10))
                        Text("Run base benchmark").font(.system(size: 12, weight: .semibold))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).disabled(!model.canRun)
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 18)
        .background(.white)
        .overlay(alignment: .top) { Divider() }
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
                        Button("Show files") { model.reveal(record.directory) }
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
        }
        .padding(17)
        .background(ink.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }
}

private extension View {
    func card() -> some View {
        background(.white, in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13).stroke(ink.opacity(0.07), lineWidth: 1))
    }
}
