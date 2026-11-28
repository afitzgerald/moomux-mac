import SwiftUI

public struct ModelVisibilitySection: View {
    private let app: AppState
    private let agent: String
    private let title: String?
    private let footer: String
    @State private var catalog: OpenCodeModelCatalog?
    @State private var discoveryError: String?

    public init(app: AppState, agent: String, title: String? = nil, footer: String) {
        self.app = app
        self.agent = agent
        self.title = title
        self.footer = footer
    }

    public var body: some View {
        let rows = app.modelRows(for: agent, catalog: catalog?.models ?? [])
        Section {
            if agent == NewSessionForm.openCode {
                if let discoveryError {
                    Text(discoveryError).foregroundStyle(.secondary)
                } else {
                    switch catalog?.status {
                    case .none:
                        ProgressView("Finding OpenCode models…")
                    case .partial:
                        Text("Some OpenCode models couldn’t be discovered.").foregroundStyle(.secondary)
                    case .unavailable:
                        Text("The computer couldn’t discover OpenCode models.").foregroundStyle(.secondary)
                    case .complete:
                        if catalog?.models.isEmpty == true {
                            Text("No OpenCode models were found.").foregroundStyle(.secondary)
                        }
                    }
                }
            } else if rows.isEmpty {
                Text("No named models are available.").foregroundStyle(.secondary)
            }
            ForEach(rows) { row in
                Toggle(row.label, isOn: Binding(
                    get: { !row.hidden },
                    set: { app.setModelExcluded(agent: agent, model: row.id, hidden: !$0) }))
                    .disabled(app.connection != .connected)
            }
        } header: {
            if let title { Text(title) }
        } footer: {
            Text(footer)
        }
        .task(id: app.connection == .connected) {
            guard agent == NewSessionForm.openCode else { return }
            guard app.connection == .connected else {
                discoveryError = "Connect to the computer to list its OpenCode models."
                return
            }
            discoveryError = nil
            do {
                let result = try await app.openCodeModelCatalog()
                if !Task.isCancelled { catalog = result }
            } catch {
                guard !Task.isCancelled else { return }
                let message = error.localizedDescription
                discoveryError = message.hasPrefix("unknown method")
                    ? "Update moomux on the connected computer to discover OpenCode models."
                    : message
            }
        }
    }
}
