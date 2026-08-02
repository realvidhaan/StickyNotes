import AppKit
import SwiftUI

/// Setup for the Notion connection.
///
/// The whole screen is built around removing the one step that actually goes wrong:
/// getting six column types right by hand. Point it at any page you've shared with your
/// integration and it builds the database itself.
struct NotionSettingsView: View {

    @State private var token = NotionConfig.token ?? ""
    @State private var target = ""
    @State private var mode: Mode = .create
    @State private var status: Status = .idle
    @State private var isEnabled = NotionConfig.isEnabled
    @State private var schema: NotionSchema? = NotionConfig.schema

    private enum Mode: String, CaseIterable, Identifiable {
        case create, connect
        var id: String { rawValue }
        var label: String {
            switch self {
            case .create: "Create one for me"
            case .connect: "Use an existing one"
            }
        }
        var prompt: String {
            switch self {
            case .create: "Paste a Notion page to build the database inside"
            case .connect: "Paste the Notion database's link"
            }
        }
    }

    private enum Status: Equatable {
        case idle
        case working(String)
        case ok(String)
        case failed(String)

        var isWorking: Bool {
            if case .working = self { return true }
            return false
        }
    }

    private var coordinator: NotionSyncCoordinator? { AppDelegate.shared?.notionSync }

    var body: some View {
        Form {
            connectionSection
            databaseSection
            if schema != nil { syncSection }
            statusSection
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Sections

    private var connectionSection: some View {
        Section {
            SecureField("Internal integration secret", text: $token)
                .textFieldStyle(.roundedBorder)
                .onSubmit { NotionConfig.token = token }

            LabeledContent("") {
                Link("Create an integration on Notion →",
                     destination: URL(string: "https://www.notion.so/my-integrations")!)
                    .font(.callout)
            }
        } header: {
            Text("Connection")
        } footer: {
            // One literal, deliberately: SwiftUI only parses markdown out of a string
            // *literal*, so concatenating with `+` would print the asterisks verbatim.
            Text("Make a new **internal** integration, copy its secret, then share the page you want to use with it from Notion's ⋯ menu → Connections.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var databaseSection: some View {
        Section("Database") {
            Picker("Database", selection: $mode) {
                ForEach(Mode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            TextField(mode.prompt, text: $target)
                .textFieldStyle(.roundedBorder)

            HStack {
                Button(mode == .create ? "Create Database" : "Connect") { connect() }
                    .buttonStyle(.borderedProminent)
                    .disabled(token.isEmpty || target.isEmpty || status.isWorking)

                if status.isWorking { ProgressView().controlSize(.small) }
                Spacer()
                if schema != nil {
                    Button("Disconnect", role: .destructive) { disconnect() }
                }
            }
        }
    }

    private var syncSection: some View {
        Section("Sync") {
            Toggle("Sync checklist items to Notion", isOn: $isEnabled)
                .onChange(of: isEnabled) { _, value in
                    NotionConfig.isEnabled = value
                    if value { coordinator?.syncEverything() }
                }

            HStack {
                Button("Sync Now") { coordinator?.syncEverything() }
                    .disabled(!isEnabled)
                Spacer()
                if let url = NotionConfig.databaseURL {
                    Link("Open in Notion →", destination: url).font(.callout)
                }
            }
        }
    }

    private var statusSection: some View {
        Section("Status") {
            switch status {
            case .idle:
                if let schema {
                    row("checkmark.circle.fill", .green, "Connected")
                    Text(schema.summary)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                } else {
                    row("circle.dashed", .secondary, "Not connected yet")
                }
            case .working(let message):
                row("arrow.triangle.2.circlepath", .secondary, message)
            case .ok(let message):
                row("checkmark.circle.fill", .green, message)
            case .failed(let message):
                row("exclamationmark.triangle.fill", .orange, message)
            }

            if let error = coordinator?.lastError, status == .idle {
                row("exclamationmark.triangle.fill", .orange, error)
            }

            syntaxLegend
        }
    }

    /// The syntax is the feature people will forget. Putting it in front of them here is
    /// cheaper than a help page nobody opens.
    private var syntaxLegend: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("On any checklist line").font(.caption.weight(.semibold))
            legend("@work:", "files it under a category instead of the note's title")
            legend("^fri", "sets a due date — also ^tomorrow, ^8/9")
            legend("!  !!  !!!", "low, medium, high priority")
            Text("Priority and ticked items reorder the list automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
        }
        .padding(.top, 2)
    }

    private func legend(_ token: String, _ meaning: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(token)
                .font(.system(.caption, design: .monospaced).weight(.medium))
                .frame(width: 68, alignment: .leading)
            Text(meaning).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ symbol: String, _ tint: Color, _ message: String) -> some View {
        Label {
            Text(message).font(.callout)
        } icon: {
            Image(systemName: symbol).foregroundStyle(tint)
        }
    }

    // MARK: - Actions

    private func connect() {
        let secret = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = NotionConfig.extractID(from: target) else {
            status = .failed(NotionError.badIdentifier.localizedDescription)
            return
        }
        NotionConfig.token = secret
        status = .working(mode == .create ? "Creating database…" : "Reading database…")

        Task {
            do {
                let resolved: (databaseID: String, dataSourceID: String, schema: NotionSchema)
                switch mode {
                case .create:
                    resolved = try await NotionAPIClient.createDatabase(
                        parentPageID: id, token: secret)
                case .connect:
                    let dataSourceID = try await NotionAPIClient.resolveDataSourceID(
                        databaseID: id, token: secret)
                    let schema = try await NotionAPIClient.fetchSchema(
                        dataSourceID: dataSourceID, token: secret)
                    resolved = (id, dataSourceID, schema)
                }

                NotionConfig.databaseID = resolved.databaseID
                NotionConfig.dataSourceID = resolved.dataSourceID
                NotionConfig.schema = resolved.schema
                schema = resolved.schema
                isEnabled = NotionConfig.isEnabled
                status = .ok(mode == .create ? "Database created." : "Connected.")
                // Everything already on the desktop belongs in Notion now.
                coordinator?.syncEverything()
            } catch {
                let message = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                status = .failed(message)
            }
        }
    }

    private func disconnect() {
        NotionConfig.forget()
        schema = nil
        token = ""
        target = ""
        status = .idle
    }
}
