//
//  ChatSupportSheets.swift
//  Conduit
//
//  Support surfaces shared by the chat header and composer. These use the
//  authenticated dashboard bridge already owned by AppState, matching the
//  React client instead of opening unauthenticated URLs in a browser.
//

import SwiftUI

struct GatewayDiagnosticsSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// The report copied last, so "Copied" clears once a newer step lands.
    @State private var copiedTimelineReport: String?
    @State private var confirmingRestart = false
    var placement: Placement = .chat

    /// Where the page opens. What this device keeps (the last connection,
    /// device reports, chat traces) shows in each, connected or not: that is
    /// when they're needed most.
    enum Placement {
        /// The chat's Gateway sheet (the header's menu or status dot).
        case chat
        /// Pushed inside Settings > Connection.
        case settings
        /// A sheet from the sign-in screen, which has no gateway to read.
        case signIn
    }

    var body: some View {
        if placement == .settings {
            page
        } else {
            NavigationStack { page }
        }
    }

    /// `/restart` asked for Restart Gateway: the chat's sheet asks, once.
    private func takeRestartAsk() {
        guard placement == .chat, appState.gatewaySheetAsksRestart else { return }
        appState.gatewaySheetAsksRestart = false
        if appState.canRestartGateway { confirmingRestart = true }
    }

    private var page: some View {
        ZStack {
            ConduitBackdrop()
            ScrollView {
                VStack(spacing: 22) {
                    if placement != .signIn { summary }
                    lastConnection
                    DeviceReportsSection()
                    ChatTracesSection()
                    if showsGatewayReports {
                        connectors
                        logs
                    }
                }
                .padding(16)
            }
        }
        .navigationTitle(placement == .chat ? AppLocalization.string("Gateway") : AppLocalization.string("Diagnostics & logs"))
        .navigationBarTitleDisplayMode(.inline)
        // Pushed, it keeps the Settings pages' bar.
        .toolbarBackground(placement == .settings ? .automatic : .hidden, for: .navigationBar)
        .toolbar {
            if placement != .settings {
                // A sheet on a Mac has no swipe to close it.
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.string("Done")) { dismiss() }
                        .accessibilityIdentifier("diagnostics.done")
                }
            }
            if placement != .signIn {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { confirmingRestart = true } label: {
                        Image(systemName: "restart")
                    }
                    .disabled(!appState.canRestartGateway)
                    .accessibilityLabel(AppLocalization.string("Restart Gateway"))
                    .accessibilityIdentifier("gateway.restart")
                    Button { Task { await appState.refreshGatewayDiagnostics() } } label: {
                        if appState.gatewayDiagnosticsLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .accessibilityLabel(AppLocalization.string("Refresh gateway diagnostics", table: .chat))
                }
            }
        }
        .gatewayRestartConfirmation(isPresented: $confirmingRestart)
        // `/restart` asks as the sheet opens (issue 4292).
        .onAppear { takeRestartAsk() }
        .onChange(of: appState.gatewaySheetAsksRestart) { _, _ in takeRestartAsk() }
        // Opening only reloads: the chat's sheet is already up, and the
        // sign-in screen has no gateway to ask.
        .task {
            guard placement != .signIn else { return }
            await appState.refreshGatewayDiagnostics()
        }
        // A reconnect (Retry, or a gateway restart coming back) or a drop
        // while the page is open reads the gateway again, so the summary
        // and the sections under it agree.
        .onChange(of: appState.isConnected) { _, _ in
            guard placement != .signIn else { return }
            Task { await appState.refreshGatewayDiagnostics() }
        }
        // A restart that ends while the page is open, from here or from
        // Settings > Connection, reads what the gateway did: the socket goes
        // through the dashboard and usually stays up, so the line above
        // rarely fires for one.
        .onChange(of: appState.activeGatewayRestart.isInProgress) { _, inProgress in
            guard placement != .signIn, !inProgress else { return }
            Task { await appState.refreshGatewayDiagnostics() }
        }
    }

    /// Connectors and gateway logs come from the gateway: shown while
    /// connected, or while an answer from before still has some.
    private var showsGatewayReports: Bool {
        guard placement != .signIn else { return false }
        let diagnostics = appState.gatewayDiagnostics
        return appState.isConnected || !(diagnostics?.connectors.isEmpty ?? true) || !(diagnostics?.logs.isEmpty ?? true)
    }

    private var summary: some View {
        let diagnostics = appState.gatewayDiagnostics
        let running = diagnostics?.gatewayRunning ?? appState.isConnected
        return ConduitSettingsSection(title: running ? AppLocalization.string("Connected") : AppLocalization.string("Disconnected"), symbol: "radio", tint: running ? .green : .red) {
            SettingsMetricRow(label: AppLocalization.string("Gateway"), value: diagnostics?.gatewayState ?? (running ? AppLocalization.string("Online", table: .chat) : AppLocalization.string("Unavailable")))
            if let version = diagnostics?.version { SettingsMetricRow(label: AppLocalization.string("Version"), value: version) }
            if let pid = diagnostics?.pid { SettingsMetricRow(label: AppLocalization.string("Process", table: .chat), value: AppLocalization.string("PID \(String(pid))", table: .chat)) }
            if let error = diagnostics?.error {
                Text(error).scaledFont(.footnote).foregroundStyle(.red)
            }
            GatewayRestartStatusView()
            if !running && !appState.activeGatewayRestart.isInProgress {
                Button { Task { await appState.reconnect() } } label: {
                    Label(AppLocalization.string("Retry connection", table: .chat), systemImage: "arrow.clockwise")
                        .scaledFont(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6).frame(minHeight: 44)
                }
                    .conduitGlassControl(cornerRadius: 16, tint: .conduitAccent.opacity(0.14))
            }
        }
    }

    /// Where the last launch, return or reconnect spent its time (#417):
    /// numbers someone on a slow network can paste into an issue. The report
    /// itself is an English diagnostic log, like the gateway logs below.
    private var lastConnection: some View {
        ConduitSettingsSection(title: AppLocalization.string("Last connection", table: .chat), symbol: "stopwatch", tint: .conduitAccent) {
            // The timeline isn't @Published, so recording a step re-renders
            // nothing. Re-read it every second while this sheet is open, so
            // steps still landing during a slow start show up, and Copy takes
            // what is on screen.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                VStack(alignment: .leading, spacing: 14) {
                    lastConnectionContent
                }
            }
        }
    }

    /// The connection timeline, then the last call from Hermes (#449), the
    /// last Grok Live, Qwen Live or Local Live call's steps, the last
    /// Read Aloud reading's (issue 1641) and the last Send tap's (issue
    /// 4716), so one Copy takes them all.
    private var lastConnectionReport: String? {
        let reports = [
            appState.connectionTimeline?.report,
            appState.connectionHistory.report(excluding: appState.connectionTimeline),
            appState.connectionDrops.report(), HermesCallTrace.shared.timeline?.report, LiveCallTrace.shared.report, LiveCallTrace.readAloud.report,
            SendTrace.shared.timeline?.report
        ].compactMap { $0 }
        return reports.isEmpty ? nil : reports.joined(separator: "\n\n")
    }

    /// What Copy takes: what shows, then each earlier connection's steps,
    /// which would be too long to show (up to 20 timelines).
    private func copiedConnectionReport(_ shown: String) -> String {
        guard let steps = appState.connectionHistory.steps(excluding: appState.connectionTimeline) else { return shown }
        return shown + "\n\nEarlier connections' steps:\n\n" + steps
    }

    @ViewBuilder
    private var lastConnectionContent: some View {
        if let report = lastConnectionReport {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(verbatim: report)
                    .scaledFont(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button {
                    UIPasteboard.general.string = copiedConnectionReport(report)
                    copiedTimelineReport = report
                } label: {
                    Label("Copy", systemImage: copiedTimelineReport == report ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.settings)
                .accessibilityLabel("Copy connection timeline")
                .accessibilityValue(copiedTimelineReport == report ? AppLocalization.string("Copied") : "")
                if copiedTimelineReport == report {
                    Text("Copied")
                        .scaledFont(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        } else {
            Text("No connection has been timed since Conduit opened.")
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var connectors: some View {
        let configuredConnectors = (appState.gatewayDiagnostics?.connectors ?? []).filter { $0.configured != false }
        return ConduitSettingsSection(title: AppLocalization.string("Connectors"), symbol: "point.3.connected.trianglepath.dotted", tint: .conduitAura) {
            if configuredConnectors.isEmpty {
                Text("No configured connectors were reported.").scaledFont(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(configuredConnectors) { connector in
                    HStack(spacing: 10) {
                        Circle().fill(connectorColor(connector.state)).frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(connector.name).scaledFont(.subheadline.weight(.medium))
                            Text([connector.state, connector.error].compactMap { $0 }.joined(separator: " · "))
                                .scaledFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private var logs: some View {
        ConduitSettingsSection(title: AppLocalization.string("Recent gateway logs", table: .chat), symbol: "text.alignleft", tint: .conduitAccent) {
            let lines = appState.gatewayDiagnostics?.logs ?? []
            if lines.isEmpty {
                Text("No gateway log lines were returned.").scaledFont(.footnote).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(lines.joined(separator: "\n"))
                        .scaledFont(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func connectorColor(_ state: String) -> Color {
        switch state.lowercased() {
        case "connected", "running", "ready", "online": return .green
        case "connecting", "starting": return .orange
        default: return .red
        }
    }
}

/// The drawer shell's + › Workspace (V2 off), which has no Artifacts: the
/// Folder tab on its own, at the chat's folder (#1389).
struct WorkspaceSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                V2LiveUpdates(appState: appState) {
                    WorkspaceFolderView(includesChat: true, handlesReveals: true)
                }
            }
            .navigationTitle(Text("Folder"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct DelegateAgentsSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    /// The chat's background processes; nil until read, or when Hermes
    /// can't say (then the section is left out).
    @State private var processes: [BackgroundProcess]?

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                ScrollView {
                    VStack(spacing: 22) {
                        ConduitSettingsSection(title: AppLocalization.string("Delegate agents"), symbol: "person.2", tint: .conduitAccent) {
                            Text(activeSummary).scaledFont(.footnote).foregroundStyle(.secondary)
                        }
                        if appState.delegateAgents.isEmpty {
                            ContentUnavailableView("No delegate agents", systemImage: "person.2.slash", description: Text("Delegate activity for this conversation will appear here."))
                                .padding(.top, 44)
                        } else {
                            ForEach(appState.delegateAgents) { agent in
                                DelegateAgentCard(agent: agent)
                            }
                        }
                        // Hermes Desktop's /agents lists these beside the
                        // agents: servers, watchers and builds left running.
                        if let processes, !processes.isEmpty {
                            ConduitSettingsSection(title: AppLocalization.string("Background processes", table: .chat), symbol: "gearshape.2", tint: .conduitAccent) {
                                Text(AppLocalization.string("Started by Hermes for this chat. They keep running until they finish or you stop them.", table: .chat))
                                    .scaledFont(.footnote).foregroundStyle(.secondary)
                            }
                            ForEach(processes) { process in
                                BackgroundProcessCard(process: process) { await loadProcesses() }
                            }
                        }
                    }
                    .padding(16)
                }
                .refreshable {
                    await appState.refreshDelegateAgents()
                    await loadProcesses()
                }
            }
            .navigationTitle("Delegate agents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .task { await appState.refreshDelegateAgents() }
        // Another chat's processes never stay on the list, another
        // combined dashboard's chat under the same id included.
        .task(id: appState.backgroundProcessChatKey) {
            processes = []
            await loadProcesses()
        }
    }

    private func loadProcesses() async {
        if let listed = await appState.loadBackgroundProcesses() {
            processes = listed
        }
    }

    private var activeSummary: String {
        let activeCount = appState.delegateAgents.filter(\.status.isActive).count
        return activeCount == 0 ? AppLocalization.string("Latest delegation activity", table: .chat) : AppLocalization.string("\(activeCount) working now", table: .chat)
    }
}

private struct DelegateAgentCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let agent: DelegateAgentActivity
    @State private var expanded = true
    @State private var steering = false
    @State private var steerText = ""
    @State private var confirmingStop = false
    @State private var showingTail = false
    @State private var working = false
    @State private var note: (text: String, isError: Bool)?

    /// Model, tool, status and how long it has run or ran (issue 1553).
    private func subtitle(at now: Date, spoken: Bool = false) -> String {
        let seconds = agent.elapsed(at: now)
        let time = spoken ? ChatStepTiming.spokenText(seconds) : ChatStepTiming.text(seconds)
        return [agent.model, agent.currentTool, agent.status.label, time].compactMap { $0 }.joined(separator: " · ")
    }

    /// Hermes takes Steer, Stop and live output only for an agent it named
    /// and still runs (#820).
    private var controllable: Bool { agent.status == .running && agent.hasGatewayID && !agent.sessionId.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Button { withAnimation { expanded.toggle() } } label: {
                    HStack(spacing: 10) {
                        Circle().fill(statusColor).frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(agent.goal.isEmpty ? AppLocalization.string("Delegate agent", table: .chat) : agent.goal).scaledFont(.subheadline.weight(.semibold)).lineLimit(2)
                            // A running agent's time counts up each second.
                            TimelineView(.periodic(from: .now, by: agent.status == .running ? 1 : 3600)) { context in
                                Text(subtitle(at: context.date))
                                    .scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    .accessibilityLabel(subtitle(at: context.date, spoken: true))
                            }
                        }
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").scaledFont(.caption).foregroundStyle(.secondary)
                    }
                }
                .tint(.primary)
                .accessibilityValue(expanded ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed"))
                if controllable {
                    controlsMenu
                }
            }
            if let note {
                Text(note.text).scaledFont(.caption).foregroundStyle(note.isError ? .red : .secondary)
            }
            if expanded {
                if agent.stream.isEmpty {
                    Text(agent.summary ?? (agent.status.isActive ? AppLocalization.string("Waiting for activity…", table: .chat) : AppLocalization.string("No stream output returned.", table: .chat)))
                        .scaledFont(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(agent.stream.suffix(10)) { line in
                        HStack(alignment: .top, spacing: 8) {
                            Text(line.kind == .tool ? "›" : "•").foregroundStyle(line.isError ? .red : .conduitAccent)
                            Text(line.text).scaledFont(.footnote).foregroundStyle(line.isError ? .red : .secondary)
                        }
                    }
                }
            }
        }
        .padding(14)
        .conduitGlassSurface(cornerRadius: 20, tint: statusColor.opacity(0.06))
        .alert("Steer this agent", isPresented: $steering) {
            TextField("What should it do differently?", text: $steerText, axis: .vertical)
            Button("Send") { sendSteer() }
                .disabled(steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Cancel", role: .cancel) { steerText = "" }
        } message: {
            Text("The agent reads this at its next step.")
        }
        .confirmationDialog("Stop this agent?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop agent", role: .destructive) { stop() }
        } message: {
            Text("The agent stops where it is. The chat carries on without its result.")
        }
        .sheet(isPresented: $showingTail) {
            DelegateAgentTailSheet(
                title: agent.goal.isEmpty ? AppLocalization.string("Delegate agent", table: .chat) : agent.goal,
                // By id alone: a resume's roster read moves the card to the
                // chat's new runtime while the sheet stays open.
                isRunning: { appState.delegateAgents.first(where: { $0.id == agent.id })?.status.isActive ?? false },
                activity: { appState.delegateAgents.first(where: { $0.id == agent.id })?.stream ?? agent.stream },
                load: { await appState.tailDelegateAgent(agent) },
                loadResults: { await appState.delegateAgentToolResults(for: $0) }
            )
        }
    }

    private var controlsMenu: some View {
        Menu {
            Button { steering = true } label: { Label("Steer…", systemImage: "arrow.triangle.turn.up.right.circle") }
            Button { showingTail = true } label: { Label("Live output", systemImage: "text.alignleft") }
            Button(role: .destructive) { confirmingStop = true } label: { Label("Stop agent", systemImage: "stop.circle") }
        } label: {
            Group {
                if working {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "ellipsis.circle").scaledFont(.body).foregroundStyle(.secondary)
                }
            }
            .frame(width: 32, height: 32)
            .contentShape(Rectangle())
        }
        .disabled(working)
        .accessibilityLabel(AppLocalization.string("Agent actions", table: .chat))
        .accessibilityIdentifier("delegateAgent.actions")
    }

    private func sendSteer() {
        guard !working else { return }
        let text = steerText
        steerText = ""
        working = true
        Task {
            let result = await appState.steerDelegateAgent(agent, text: text)
            working = false
            switch result {
            case .done: note = (AppLocalization.string("Sent. The agent reads it at its next step.", table: .chat), false)
            case .notRunning: note = (AppLocalization.string("This agent has already finished.", table: .chat), true)
            case .failed:
                // Kept for Steer… again, so a dropped send isn't retyped.
                steerText = text
                note = (AppLocalization.string("Couldn't reach this agent.", table: .chat), true)
            }
        }
    }

    private func stop() {
        guard !working else { return }
        working = true
        Task {
            let result = await appState.interruptDelegateAgent(agent)
            working = false
            switch result {
            case .done: note = nil
            case .notRunning: note = (AppLocalization.string("This agent has already finished.", table: .chat), true)
            case .failed: note = (AppLocalization.string("Couldn't reach this agent.", table: .chat), true)
            }
        }
    }

    private var statusColor: Color {
        switch agent.status {
        case .queued: return .orange
        case .running: return .conduitAccent
        case .completed: return .green
        case .failed: return .red
        case .interrupted: return .secondary
        }
    }
}

/// One background process Hermes runs for the chat: its command, how long
/// it has run, its newest output, and Stop.
struct BackgroundProcessCard: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @EnvironmentObject private var appState: AppState
    let process: BackgroundProcess
    /// Reads the list again once one stopped.
    let reload: () async -> Void
    @State private var confirmingStop = false
    @State private var working = false
    @State private var failure: String?

    private var subtitle: String {
        var parts: [String] = []
        if let uptime = process.uptimeSeconds, let time = ChatStepTiming.text(TimeInterval(uptime)) { parts.append(time) }
        if let pid = process.pid { parts.append("PID \(pid)") }
        if !process.isRunning { parts.append(AppLocalization.string("Exited", table: .chat)) }
        if let cwd = process.cwd, !cwd.isEmpty { parts.append(cwd) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(process.isRunning ? Color.conduitAccent : Color.secondary).frame(width: 9, height: 9).padding(.top, 5)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: process.command.isEmpty ? process.id : process.command)
                        .scaledFont(.subheadline.monospaced().weight(.semibold))
                        .lineLimit(3)
                    if !subtitle.isEmpty {
                        Text(verbatim: subtitle).scaledFont(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                Spacer()
                if process.isRunning {
                    Button { confirmingStop = true } label: {
                        Group {
                            if working {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "stop.circle").scaledFont(.body).foregroundStyle(.red)
                            }
                        }
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(working)
                    .accessibilityLabel(AppLocalization.string("Stop process", table: .chat))
                }
            }
            if !process.output.isEmpty {
                Text(verbatim: process.output)
                    .scaledFont(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
            if let failure {
                Text(verbatim: failure).scaledFont(.caption).foregroundStyle(.red)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .conduitGlassSurface(cornerRadius: 20, tint: Color.conduitAccent.opacity(0.04))
        .confirmationDialog(AppLocalization.string("Stop this process?", table: .chat), isPresented: $confirmingStop, titleVisibility: .visible) {
            Button(AppLocalization.string("Stop process", table: .chat), role: .destructive) { stop() }
        } message: {
            Text(AppLocalization.string("Hermes ends it on your host. Anything it was serving or watching stops with it.", table: .chat))
        }
    }

    private func stop() {
        guard !working else { return }
        working = true
        failure = nil
        Task {
            failure = await appState.killBackgroundProcess(process)
            working = false
            await reload()
        }
    }
}

/// The end of one delegate agent's live transcript, read again every two
/// seconds while the agent runs (#820).
/// One tool call in an agent's Live output (issue 4544): the chat's icon and
/// words for the tool, what it was about beside them, and a chevron that
/// opens the tool's own name, what it was given and what it returned under
/// the row, when Hermes has either.
struct SubagentToolRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let name: String
    let preview: String?
    let arguments: String?
    var result: String? = nil
    let opened: Bool
    let toggle: () -> Void

    private var style: ChatStepStyle { ChatStepStyle(toolName: name) }
    private var label: ChatStepLabel { ChatStepLabel(toolName: name, input: arguments) }
    /// What the collapsed row says it was about: the preview's first line,
    /// else the subject the arguments name.
    private var about: String? { Self.about(preview: preview, label: label, arguments: arguments) }

    static func about(preview: String?, label: ChatStepLabel, arguments: String?) -> String? {
        if let preview, let first = preview.split(whereSeparator: \.isNewline).first {
            return String(first)
        }
        return label.subjectLine ?? ChatStepSubject.argument(from: arguments)
    }

    /// Whether a tap opens the row: one with neither a preview nor a result
    /// has nothing to show under it, so it stays inert.
    static func opens(preview: String?, result: String? = nil) -> Bool { preview != nil || result != nil }

    private var opens: Bool { Self.opens(preview: preview, result: result) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if opens { toggle() }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    ChatStepIcon(symbol: style.symbol, tint: style.tint, size: 22)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 2) { title; aboutText }
                    } else {
                        title
                        aboutText
                    }
                    Spacer(minLength: 4)
                    if opens {
                        Image(systemName: "chevron.right")
                            .scaledFont(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(opened ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!opens)
            .accessibilityElement(children: .combine)
            .accessibilityValue(!opens ? "" : (opened ? AppLocalization.string("Expanded") : AppLocalization.string("Collapsed")))
            if opened, opens {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: name)
                        .scaledFont(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                    if let preview { detail(preview, style: result == nil ? .secondary : .tertiary) }
                    if let result { detail(result, style: .secondary) }
                }
                .padding(.leading, 30)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detail(_ text: String, style: HierarchicalShapeStyle) -> some View {
        Text(verbatim: text)
            .scaledFont(.caption.monospaced())
            .foregroundStyle(style)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var title: some View {
        Text(label.doneTitle)
            .scaledFont(.footnote.weight(.medium))
            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
            .layoutPriority(1)
    }

    @ViewBuilder private var aboutText: some View {
        if let about {
            Text(verbatim: about)
                .scaledFont(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                .truncationMode(.tail)
        }
    }
}

/// What an agent's Live output sheet shows for the transcript it has and the
/// card's own lines: the stored transcript's rows (each tool call as a row,
/// what the agent said as text), the live tail as text, the card's lines
/// while no transcript arrived, or a state while it loads or has none.
enum DelegateAgentTailContent: Equatable {
    case transcript([SubagentTail.Entry])
    case text(String)
    case cardLines([DelegateAgentActivity.StreamLine])
    case loading
    case empty(failed: Bool)

    init(tail: SubagentTail?, lines: [DelegateAgentActivity.StreamLine], loaded: Bool, failed: Bool) {
        if let tail, tail.available, !tail.text.isEmpty, !tail.entries.isEmpty {
            self = .transcript(tail.entries)
        } else if let tail, tail.available, !tail.text.isEmpty {
            self = .text(tail.text)
        } else if !lines.isEmpty {
            self = .cardLines(lines)
        } else if !loaded {
            self = .loading
        } else {
            self = .empty(failed: failed)
        }
    }
}

/// When the Live output sheet asks what its tool rows returned: once for each
/// call, and no more after three reads that failed, so a dashboard that can't
/// answer isn't asked at every poll. What was read stays through a poll that
/// has the live log instead of rows.
struct SubagentResultReads {
    private var asked: Set<String> = []
    private var known: [String: String] = [:]
    private var failures = 0

    func wants(_ tail: SubagentTail) -> Bool {
        tail.childSessionID?.isEmpty == false && failures < 3 && !tail.unansweredCalls.isSubset(of: asked)
    }

    /// `returned`: nil when the read failed.
    mutating func note(_ tail: SubagentTail, returned: [String: String]?) {
        guard let returned else { failures += 1; return }
        asked.formUnion(tail.unansweredCalls)
        known.merge(returned) { $1 }
    }

    func filling(_ tail: SubagentTail) -> SubagentTail { known.isEmpty ? tail : tail.withResults(known) }
}

/// What the Live output sheet shows of an agent, read every two seconds while
/// it runs and until its tools' results are in.
@MainActor
final class SubagentTailReader: ObservableObject {
    @Published private(set) var tail: SubagentTail?
    @Published private(set) var lines: [DelegateAgentActivity.StreamLine] = []
    @Published private(set) var loaded = false
    @Published private(set) var failed = false
    /// The tool rows opened, by their call's id (issue 4544).
    @Published var openedTools: Set<String> = []
    private var results = SubagentResultReads()

    func follow(
        isRunning: () -> Bool,
        activity: () -> [DelegateAgentActivity.StreamLine],
        load: () async -> SubagentTail?,
        loadResults: (SubagentTail) async -> [String: String]?,
        pause: () async -> Void = { try? await Task.sleep(for: .seconds(2)) }
    ) async {
        set(\.lines, activity())
        while !Task.isCancelled {
            // Before the reads: an agent that ends during them gets one
            // more poll, for its last rows.
            let running = isRunning()
            let next = (await load()).map { results.filling($0) }
            set(\.failed, next == nil)
            if let next {
                set(\.openedTools, SubagentTail.keptOpen(openedTools, was: tail?.entries ?? [], now: next.entries))
                set(\.tail, next)
            }
            set(\.lines, activity())
            set(\.loaded, true)
            var retry = false
            // A read that failed leaves the rows up, and their results still
            // to ask for (issue 5357).
            if let rows = tail, results.wants(rows) {
                let returned = await loadResults(rows)
                guard !Task.isCancelled else { return }
                results.note(rows, returned: returned)
                set(\.tail, results.filling(rows))
                retry = results.wants(rows)
            }
            guard running || retry else { return }
            await pause()
        }
    }

    /// Only a change redraws the sheet.
    private func set<Value: Equatable>(_ field: ReferenceWritableKeyPath<SubagentTailReader, Value>, _ value: Value) {
        if self[keyPath: field] != value { self[keyPath: field] = value }
    }
}

private struct DelegateAgentTailSheet: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    let title: String
    let isRunning: () -> Bool
    /// The card's own lines, shown when Hermes sends no transcript, so the
    /// sheet never reads emptier than the card under it (issue 4360).
    let activity: () -> [DelegateAgentActivity.StreamLine]
    let load: () async -> SubagentTail?
    /// What the rows' tools returned, read once the rows are up; nil when
    /// that read failed, and the rows stand as they are.
    let loadResults: (SubagentTail) async -> [String: String]?
    @StateObject private var reader = SubagentTailReader()
    /// New output scrolls into view until the reader drags or opens a
    /// tool row; Latest resumes.
    @State private var following = true

    @ViewBuilder private func truncatedCaption(_ tail: SubagentTail?) -> some View {
        if tail?.truncated == true {
            Text("Showing the latest output only.").scaledFont(.caption).foregroundStyle(.secondary)
        }
    }

    /// Which of the sheet's layouts the loaded transcript and the card's lines call for.
    private var content: DelegateAgentTailContent {
        DelegateAgentTailContent(tail: reader.tail, lines: reader.lines, loaded: reader.loaded, failed: reader.failed)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                ConduitBackdrop()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            // The stored transcript's rows as rows, a tool Hermes kept no result for
                            // included; the live tail is text alone (issue 4544). Which layout is
                            // shown is `DelegateAgentTailContent`'s call, tested apart from the view.
                            switch content {
                            case .transcript(let entries):
                                truncatedCaption(reader.tail)
                                ForEach(entries) { entry in
                                    switch entry {
                                    case .said(_, let text):
                                        Text(verbatim: text)
                                            .scaledFont(.caption.monospaced())
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    case .tool(let id, let name, let preview, let arguments, let result):
                                        SubagentToolRow(name: name, preview: preview, arguments: arguments, result: result,
                                                        opened: reader.openedTools.contains(id)) {
                                            withAnimation(.snappy) {
                                                if reader.openedTools.contains(id) {
                                                    reader.openedTools.remove(id)
                                                } else {
                                                    // Reading: new output no longer pulls the sheet down
                                                    // (closing a row leaves following as it was).
                                                    following = false
                                                    reader.openedTools.insert(id)
                                                }
                                            }
                                        }
                                    }
                                }
                            case .text(let text):
                                truncatedCaption(reader.tail)
                                Text(verbatim: text)
                                    .scaledFont(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            case .cardLines(let cardLines):
                                // The card's lines show at once; the caption
                                // once Hermes' reads have come back empty.
                                if reader.loaded {
                                    Text(AppLocalization.string("Hermes didn't send this agent's full output, so this is its recent activity.", table: .chat))
                                        .scaledFont(.caption).foregroundStyle(.secondary)
                                }
                                ForEach(cardLines) { line in
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(line.kind == .tool ? "›" : "•").foregroundStyle(line.isError ? .red : .conduitAccent)
                                        Text(line.text).scaledFont(.footnote).foregroundStyle(line.isError ? .red : .secondary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            case .loading:
                                ProgressView().frame(maxWidth: .infinity).padding(.top, 44)
                            case .empty(let failed):
                                ContentUnavailableView(
                                    failed ? AppLocalization.string("Couldn't load output", table: .chat) : AppLocalization.string("No output yet", table: .chat),
                                    systemImage: "text.alignleft",
                                    description: Text(failed ? AppLocalization.string("Hermes didn't send this agent's output.", table: .chat) : AppLocalization.string("Output appears here once the agent writes some.", table: .chat))
                                )
                                .padding(.top, 44)
                            }
                            Color.clear.frame(height: 1).id("end")
                        }
                        .padding(16)
                    }
                    .simultaneousGesture(DragGesture().onChanged { _ in following = false })
                    .onChange(of: reader.tail) { _, _ in
                        if following { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .onChange(of: reader.lines) { _, _ in
                        if following { proxy.scrollTo("end", anchor: .bottom) }
                    }
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            if !following {
                                Button {
                                    following = true
                                    withAnimation { proxy.scrollTo("end", anchor: .bottom) }
                                } label: {
                                    Label("Latest", systemImage: "arrow.down.to.line")
                                }
                                .accessibilityLabel(AppLocalization.string("Jump to latest activity", table: .chat))
                            }
                        }
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .task {
            await reader.follow(isRunning: isRunning, activity: activity, load: load, loadResults: loadResults)
        }
    }
}

/// iOS's own MetricKit reports for Conduit (MetricKitReports): a short
/// English summary of the latest day and a file to share, for battery and
/// data questions. Nothing here is uploaded; a new crash or hang is
/// offered once on its own card (CrashReportOffer).
private struct DeviceReportsSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @State private var loaded: MetricKitReports.Loaded?
    @State private var loading = false

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Device reports", table: .chat), symbol: "chart.bar.doc.horizontal", tint: .conduitAccent) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Usage, network and hang reports iOS makes about once a day. They stay on this device until you share them.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Text("After a crash or freeze, Conduit asks once whether to send that report to its developer.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if let summary = loaded?.summary, !summary.isEmpty {
                    // A summary, so it wraps rather than scrolling sideways.
                    Text(verbatim: summary.text)
                        .scaledFont(.caption.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if loading {
                    ProgressView().controlSize(.small)
                } else if let exportURL = loaded?.exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share device reports", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.settings)
                    .accessibilityLabel(AppLocalization.string("Share device reports"))
                    .accessibilityIdentifier("diagnostics.shareDeviceReports")
                } else if loaded?.exportFailed == true {
                    // Reports are stored but the file to share isn't: say so
                    // rather than leave the page looking empty.
                    Text("Couldn't write the device reports file.")
                        .scaledFont(.footnote)
                        .foregroundStyle(.red)
                    Button { Task { await load() } } label: {
                        Label("Try again", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.settings)
                    .accessibilityIdentifier("diagnostics.retryDeviceReports")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await load() }
    }

    private func load() async {
        guard !loading else { return }
        loading = true
        loaded = await MetricKitReports.shared.load()
        loading = false
    }
}

/// Chat traces (#1533): what the chat recorder saved when a chat jumped,
/// stalled or stopped scrolling, and what it holds now, to send to
/// Conduit's developer or share.
private struct ChatTracesSection: View {
    @ObservedObject var appLanguage = AppLanguageStore.shared
    @State private var exportURL: URL?
    @State private var canSend = false
    @State private var sending = false
    @State private var result: ChatTraceUpload.Result?

    var body: some View {
        ConduitSettingsSection(title: AppLocalization.string("Chat traces", table: .chat), symbol: "waveform.path.ecg", tint: .conduitAccent) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Conduit notes how the open chat scrolls and lays out: row counts, sizes and timings, never what the messages say. When a chat jumps, freezes, stops scrolling or shows none of its messages, it saves the last few minutes on this device.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                Text("If a chat jumped or got stuck, send its traces right after, while they still hold that moment.")
                    .scaledFont(.footnote)
                    .foregroundStyle(.secondary)
                if sending {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(Text(AppLocalization.string("Sending…")))
                } else if let result, result != .nothing {
                    Text(verbatim: result == .sent ? AppLocalization.string("Report sent. Thank you!") : AppLocalization.string("Couldn't send the report"))
                        .scaledFont(.footnote)
                        .foregroundStyle(result == .sent ? Color.secondary : Color.red)
                }
                Button { Task { await send() } } label: {
                    Label("Send to Conduit's developer", systemImage: "paperplane")
                }
                .buttonStyle(.settings)
                .disabled(!canSend || sending)
                .accessibilityLabel(AppLocalization.string("Send to Conduit's developer"))
                .accessibilityIdentifier("diagnostics.sendChatTraces")
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share chat traces", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.settings)
                    .accessibilityLabel(AppLocalization.string("Share chat traces"))
                    .accessibilityIdentifier("diagnostics.shareChatTraces")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await load() }
    }

    /// The share file and whether there's anything to send, off the main
    /// thread: up to five traces of a few hundred kilobytes.
    private func load() async {
        let current = ChatViewportTrace.shared.lines(last: ChatTraceStore.maxRingLines)
        let (url, saved) = await Task.detached(priority: .utility) { () -> (URL?, Int) in
            let store = ChatTraceStore()
            return (store.writeExport(current: current), store.traces().count)
        }.value
        exportURL = url
        canSend = !current.isEmpty || saved > 0
    }

    private func send() async {
        sending = true
        result = await ChatTraceUpload.sendAll()
        sending = false
        await load()
    }
}
