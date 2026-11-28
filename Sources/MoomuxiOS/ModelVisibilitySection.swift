import MoomuxKit
import SwiftUI

struct ModelVisibilitySection: View {
    let app: AppState
    let agent: String
    let computerName: String
    @State private var catalog: OpenCodeModelCatalog?
    @State private var discoveryError: String?

    private var isOpenCode: Bool { agent == NewSessionForm.openCode }

    var body: some View {
        let rows = isOpenCode ? app.openCodeModelRows(discovered: catalog?.models ?? []) : app.modelRows(for: agent)
        Section {
            if isOpenCode {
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
        } footer: {
            Text("Model visibility is shared across projects on \(computerName).")
        }
        .task(id: app.connection == .connected) {
            guard isOpenCode else { return }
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
