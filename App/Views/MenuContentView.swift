import PowerCore
import PowerShared
import SwiftUI

struct MenuContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 12)

            VStack(spacing: 8) {
                callouts
                ForEach(SparkID.allCases) { SparkMenuRow(id: $0) }
                if let notice = model.notice, Date().timeIntervalSince(notice.at) < 600 {
                    NoticeView(notice: notice)
                }
            }
            .padding(.horizontal, 10)

            Divider().padding(.top, 12)

            ConnectXMenuControl()

            Divider()

            Toggle(isOn: Binding(get: { model.config.monitoringEnabled }, set: { model.setMonitoring($0) })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Monitoring")
                    Text("Reads both plugs and keeps this Mac awake")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            HStack(spacing: 4) {
                FooterButton(title: "Dashboard", symbol: "chart.xyaxis.line") { AppWindows.dashboard(openWindow) }
                FooterButton(title: "Settings…", symbol: "gearshape") { AppWindows.settings(openSettings) }
                Spacer()
                FooterButton(title: "Quit", symbol: nil) { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(width: 380)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Sparkline").font(.headline)
                    if model.simulate {
                        Text("Simulation")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.orange.opacity(0.15), in: Capsule())
                    }
                }
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if model.totalWatts != nil {
                WattsText(watts: model.totalWatts, size: 22)
                    .help("Combined draw of both Sparks")
            }
        }
    }

    private var subtitle: String {
        if !model.config.monitoringEnabled { return "Monitoring paused" }
        if model.totalWatts != nil { return "Total draw" }
        return "Monitoring"
    }

    @ViewBuilder
    private var callouts: some View {
        if model.needsSetup {
            Callout(text: "Add your Tapo account and plug addresses to start.", symbol: "wrench.and.screwdriver.fill",
                    tint: .accentColor, actionTitle: "Set Up…") { AppWindows.settings(openSettings) }
        }
        if model.authPaused {
            Callout(text: "Tapo rejected the login, so polling is paused.", symbol: "lock.trianglebadge.exclamationmark.fill",
                    actionTitle: "Retry") { model.retryPolling() }
        }
        if !model.networkAvailable {
            Callout(text: "No network. Readings resume when it's back.", symbol: "wifi.slash")
        }
    }
}

private struct ConnectXMenuControl: View {
    @Environment(AppModel.self) private var model
    @State private var confirmDisable = false

    private var allOn: Bool {
        SparkID.allCases.allSatisfy { model.connectX.states[$0]?.power == .on }
    }

    private var allOff: Bool {
        SparkID.allCases.allSatisfy { model.connectX.states[$0]?.power == .off }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("ConnectX-7")
                    Text("High-speed link between the Sparks")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if model.connectX.isChanging {
                    ProgressView().controlSize(.small)
                } else if allOn || allOff {
                    Toggle("ConnectX-7 adapters", isOn: Binding(
                        get: { allOn },
                        set: { enabled in
                            if enabled { change(true) } else { confirmDisable = true }
                        }
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                } else {
                    Button("On") { change(true) }
                    Button("Off") { confirmDisable = true }
                }
            }
            ForEach(SparkID.allCases) { id in
                statusRow(id)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .alert("Turn off ConnectX-7?", isPresented: $confirmDisable) {
            Button("Cancel", role: .cancel) {}
            Button("Turn Off", role: .destructive) { change(false) }
        } message: {
            Text("The connection between the Sparks will stop. Stop any jobs using it before continuing.")
        }
    }

    private func statusRow(_ id: SparkID) -> some View {
        let state = model.connectX.states[id]
        return Text("\(model.config.spark(id).name): \(status(state))")
            .font(.caption)
            .foregroundStyle(state?.error == nil ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func status(_ state: ConnectXState?) -> String {
        guard let state else { return "Checking…" }
        if let error = state.error { return error }
        switch state.power {
        case .off: return "Adapter off"
        case .unknown: return "Status unavailable"
        case .on:
            if state.linkUp == true, let speed = state.speedMbps { return "On · \(speed / 1000) Gb/s negotiated" }
            if state.linkUp == true { return "On · link up" }
            if state.linkUp == false { return "On · link down" }
            return "On · link unknown"
        }
    }

    private func change(_ enabled: Bool) {
        Task { await model.connectX.setEnabled(enabled) }
    }
}

private struct FooterButton: View {
    let title: String
    let symbol: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct SparkMenuRow: View {
    @Environment(AppModel.self) private var model
    let id: SparkID

    var body: some View {
        let config = model.config.spark(id)
        let state = model.state(id)
        let probe = model.health.probe(id)
        let activity = ActivityStyle(probe: probe, checked: model.health.updatedAt != nil || model.simulate, status: state.computer)

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                StatusIcon(status: state.computer)
                    .font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text(config.name).font(.headline)
                    Text(detail(state, config: config, activity: activity, probe: probe))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                WattsText(watts: state.watts, size: 22)
            }

            if config.hasPlug {
                Badge(text: activity.label, symbol: activity.symbol, tint: activity.tint)
            }

            if config.hasPlug, let error = state.error {
                Label(error.errorDescription ?? error.summary, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }

            if let operation = model.operations[id] {
                OperationProgress(text: operation)
            } else if config.hasPlug {
                SparkActions(id: id, style: .compact)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func detail(_ state: SparkLiveState, config: SparkConfig, activity: ActivityStyle, probe: SparkProbe) -> String {
        guard config.hasPlug else { return "Not set up" }
        var parts: [String] = []
        if let name = probe.workload.processes.first?.name {
            parts.append(name)
            if let util = probe.workload.gpuUtilization { parts.append("GPU \(util)%") }
        } else if !probe.workload.containers.isEmpty {
            parts.append(probe.workload.containers[0].name)
        } else if model.health.updatedAt != nil {
            parts.append(activity.label)
        }
        parts.append(state.computer.label)
        if let at = state.lastReadingAt { parts.append(Format.time(at)) }
        return parts.joined(separator: " · ")
    }
}
