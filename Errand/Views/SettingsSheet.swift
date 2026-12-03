import ErrandCore
import SwiftUI

struct SettingsSheet: View {
    let store: TodoStore

    @Environment(\.dismiss) private var dismiss
    @State private var showingQRScanner: Bool = false
    @State private var pairingInput: String = ""
    @State private var manualServerURL: String = ""
    @State private var manualToken: String = ""
    @State private var useBearerMode: Bool = false
    @State private var isConnecting: Bool = false
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            Form {
                connectionSection
                if store.connectionStatus.isConnected {
                    projectSection
                }
                agentSection
                promptSection
            }
            .scrollContentBackground(.hidden)
            .background(Color.errandBackground)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.white)
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingQRScanner) {
            QRScannerSheet { scanned in
                showingQRScanner = false
                pairingInput = scanned
                Task { await connectFromPairLink(scanned) }
            }
        }
    }

    // MARK: - Connection

    private var connectionSection: some View {
        Section {
            if let creds = store.credentials {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(creds.environmentLabel)
                            .font(.headline)
                            .foregroundStyle(Color.white)
                        Text(creds.baseURL.absoluteString)
                            .font(.caption)
                            .foregroundStyle(Color.errandSecondaryText)
                    }
                    Spacer()
                    statusBadge
                }

                Button("Reconnect") {
                    Task { await store.connectIfConfigured() }
                }
                .foregroundStyle(Color.white)

                Button("Disconnect", role: .destructive) {
                    Task { await store.disconnect() }
                }
            } else {
                Button {
                    showingQRScanner = true
                } label: {
                    Label("Scan `t3 pair` QR Code", systemImage: "qrcode.viewfinder")
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.white)
                }

                VStack(alignment: .leading, spacing: 8) {
                    TextField("Paste https://<host>/pair#token=…", text: $pairingInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("settings-pair-url-field")

                    Button {
                        Task { await connectFromPairLink(pairingInput) }
                    } label: {
                        HStack {
                            if isConnecting { ProgressView().tint(.black) }
                            Text("Pair with Link")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .foregroundStyle(Color.black)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .disabled(isConnecting || pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("settings-pair-submit-button")
                }
                .padding(.vertical, 4)

                DisclosureGroup("Manual server & token") {
                    TextField("Server URL (https://your-host.ts.net)", text: $manualServerURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    SecureField(useBearerMode ? "Scoped bearer access token" : "One-time pairing code", text: $manualToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("Long-lived bearer token", isOn: $useBearerMode)
                    Button("Connect") {
                        Task { await connectManually() }
                    }
                    .disabled(isConnecting || manualServerURL.isEmpty || manualToken.isEmpty)
                }
            }

            if let localError {
                Text(localError)
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.95, green: 0.4, blue: 0.4))
            }
        } header: {
            Text("T3 Code Server")
        } footer: {
            Text("Run `t3 pair --tailscale --scope orchestration:read --scope orchestration:operate` on your host. HTTPS is required; tokens with broader permissions are refused.")
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch store.connectionStatus {
        case .connected:
            Label("Connected", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .connecting:
            ProgressView()
        case .expired:
            Text("Expired")
                .font(.caption)
                .foregroundStyle(Color.errandAmber)
        case .error:
            Text("Offline")
                .font(.caption)
                .foregroundStyle(.red)
        case .disconnected:
            Text("Disconnected")
                .font(.caption)
                .foregroundStyle(Color.errandSecondaryText)
        }
    }

    // MARK: - Project

    private var projectSection: some View {
        @Bindable var bindableStore = store
        return Section("Target Project") {
            if store.projects.isEmpty {
                Text("No active projects found on server.")
                    .foregroundStyle(Color.errandSecondaryText)
            } else {
                Picker("Project", selection: $bindableStore.selectedProjectId) {
                    ForEach(store.projects) { project in
                        Text(project.title).tag(Optional(project.id))
                    }
                }
                .accessibilityIdentifier("settings-project-picker")
            }
        }
    }

    // MARK: - Agent Defaults (Runtime Mode only — model follows T3 project default)

    private var agentSection: some View {
        @Bindable var bindableStore = store
        return Section {
            Picker("Runtime Mode", selection: $bindableStore.runtimeMode) {
                ForEach(T3RuntimeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
        } header: {
            Text("Agent")
        } footer: {
            Text("Threads use the target project's default model configured in T3 Code.")
        }
    }

    // MARK: - Prompt Template

    private var promptSection: some View {
        @Bindable var bindableStore = store
        return Section {
            TextEditor(text: $bindableStore.promptTemplate)
                .font(.system(size: 13, design: .monospaced))
                .frame(minHeight: 150)

            Button("Reset to Default") {
                store.resetPromptTemplate()
            }
            .foregroundStyle(Color.errandAmber)
        } header: {
            Text("Prompt Template")
        } footer: {
            Text("Use {{todo}} and {{notes}}. Status callback instructions are appended automatically when dispatching.")
        }
    }

    // MARK: - Actions

    private func connectFromPairLink(_ raw: String) async {
        isConnecting = true
        localError = nil
        defer { isConnecting = false }
        do {
            try await store.pairWithLink(raw)
            pairingInput = ""
        } catch {
            localError = error.localizedDescription
        }
    }

    private func connectManually() async {
        isConnecting = true
        localError = nil
        defer { isConnecting = false }
        do {
            let url = try T3AuthClient.normalizeBaseURL(manualServerURL)
            if useBearerMode {
                try await store.connectWithBearerToken(baseURL: url, bearerToken: manualToken)
            } else {
                try await store.pair(baseURL: url, pairingToken: manualToken)
            }
            manualToken = ""
        } catch {
            localError = error.localizedDescription
        }
    }
}
