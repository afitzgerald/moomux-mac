import MoomuxKit
import SwiftUI

struct SettingsScreen: View {
    @Bindable var app: AppState
    let computerName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                NavigationLink("Agents & Models") {
                    AgentsAndModelsScreen(app: app, computerName: computerName)
                }
                Section {
                    Toggle("Open New Sessions", isOn: $app.autoFocusNewSession)
                    if let config = app.config {
                        Toggle("Send First Prompt by Default", isOn: Binding(
                            get: { config.autoSubmitDefault }, set: { app.setAutoSubmitDefault($0) }))
                            .disabled(app.connection != .connected || app.busy != nil)
                        Toggle("Include a Terminal Pane", isOn: Binding(
                            get: { !config.noTerminalPane }, set: { app.setTerminalPane($0) }))
                            .disabled(app.connection != .connected || app.busy != nil)
                    }
                } header: {
                    Text("New Sessions")
                } footer: {
                    Text("Opening new sessions is an iPhone preference. The prompt and terminal pane defaults are shared on \(computerName).")
                }
                Section("This iPhone") {
                    Toggle("Show Project Emoji", isOn: $app.showProjectEmoji)
                    Toggle("Open PRs in MergeRight", isOn: $app.mergeRightLinks)
                }
                NavigationLink("Usage Settings") {
                    UsageSettingsScreen(app: app, computerName: computerName)
                }
                if app.connection != .connected {
                    Text("Connect to \(computerName) to edit shared settings.").foregroundStyle(.secondary)
                }
            }
            .settingsError(app)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

struct AgentsAndModelsScreen: View {
    let app: AppState
    let computerName: String

    var body: some View {
        let modelAgents = app.modelSettingsAgents
        Form {
            Section {
                ForEach(app.allAgentNames, id: \.self) { agent in
                    let shown = !app.hiddenAgents.contains(agent)
                    Toggle(agentName(agent), isOn: Binding(
                        get: { shown }, set: { app.setAgentHidden(agent, hidden: !$0) }))
                        .disabled(shown && app.agentNames.count == 1)
                }
            } header: {
                Text("Agents on This iPhone")
            } footer: {
                Text("Choose which agents appear in the iPhone’s pickers. Keep at least one visible.")
            }
            Section {
                if modelAgents.isEmpty {
                    Text("No model lists are available yet.").foregroundStyle(.secondary)
                }
                ForEach(modelAgents, id: \.self) { agent in
                    NavigationLink(agentName(agent)) {
                        Form {
                            ModelVisibilitySection(app: app, agent: agent,
                                                   footer: "Model visibility is shared across projects on \(computerName).")
                        }
                        .settingsError(app)
                        .navigationTitle("\(agentName(agent)) Models")
                    }
                }
            } header: {
                Text("Models Shared on \(computerName)")
            } footer: {
                Text("Choose which named models appear in Moomux’s pickers. The agent’s default stays available.")
            }
        }
        .navigationTitle("Agents & Models")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func agentName(_ agent: String) -> String {
        agent == NewSessionForm.openCode ? "OpenCode" : agent.capitalized
    }
}

struct UsageSettingsScreen: View {
    @Bindable var app: AppState
    let computerName: String

    var body: some View {
        Form {
            Section("Display on This iPhone") {
                Toggle("Show free quota", isOn: $app.showFreeQuota)
            }
            Section("Claude Usage on \(computerName)") {
                if app.connection == .connected {
                    let advice = UsageSetup.advice(showing: app.usage != nil, setup: app.usageSetup)
                    Text(advice.status)
                    if let command = advice.command {
                        Text(command).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                } else {
                    Text("Connect to \(computerName) to check usage setup.").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Usage Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private extension View {
    func settingsError(_ app: AppState) -> some View {
        alert("Couldn’t save setting", isPresented: Binding(
            get: { app.actionError != nil },
            set: { if !$0 { app.actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.actionError ?? "")
        }
    }
}
