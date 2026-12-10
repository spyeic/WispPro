import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: PhoneModel
    @State private var address = ""
    @State private var key = ""
    @State private var revealKey = false
    @State private var testing = false
    @State private var testResult: Result<ServerStatus, APIError>?
    @State private var confirmingClear = false
    @State private var clearing = false
    @State private var clearError: String?

    var body: some View {
        Form {
            Section {
                TextField("192.168.1.20:8787 or mymac.local", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("macAddress")
                HStack {
                    Group {
                        if revealKey { TextField("Pairing key", text: $key) } else { SecureField("Pairing key", text: $key) }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("pairingKey")
                    Button { revealKey.toggle() } label: { Image(systemName: revealKey ? "eye.slash" : "eye") }
                        .buttonStyle(.borderless)
                }
                if model.pairing.keychainFailed {
                    Label("The Keychain refused the key; it is kept only until Wisp quits. Build with signing (even ad-hoc for the simulator).",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Button("Save and Test Connection") { saveAndTest() }
                    .disabled(address.isEmpty || key.isEmpty || testing)
                    .accessibilityIdentifier("saveTest")
            } header: {
                Text("Mac")
            } footer: {
                Text("The Wisp service on your Mac prints its address and pairing key when it starts. The key is stored in the Keychain and sent to your Apple Watch over the paired-device link.")
            }

            Section("Connection") {
                if testing {
                    HStack { ProgressView(); Text("Testing…") }
                } else if let testResult {
                    switch testResult {
                    case .success(let s):
                        Label("Connected to \(s.serverName ?? "Mac")", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        if s.runnerReady == false, let e = s.runnerError {
                            Label(e.message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                    case .failure(let e):
                        Label(e.errorDescription ?? "Failed", systemImage: "xmark.octagon.fill").foregroundStyle(.red)
                    }
                } else {
                    Text(model.isPaired ? "Saved. Tap Save and Test to check." : "Not configured.")
                        .foregroundStyle(.secondary)
                }
            }

            if let s = model.serverStatus {
                Section("Where your questions go") {
                    Label(s.dataLeavesLan
                          ? "Questions and images are sent through your Mac to a cloud model service (\(s.model ?? "model"))."
                          : "Questions and images stay on your local network; your Mac answers with a local model (\(s.model ?? "model")).",
                          systemImage: s.dataLeavesLan ? "cloud" : "house")
                    LabeledContent("Mode", value: AnswerFooter.modeDescription(s.inferenceMode ?? "unknown"))
                    if let l = s.limits {
                        LabeledContent("Limits", value: "\(l.maxImages) photos, \(l.maxImageBytes / 1_048_576) MB each")
                    }
                }
            }

            Section("Apple Watch") {
                Text(PhoneWatchLink.shared.watchStatus).font(.footnote)
                Text("The watch downloads answers from the Mac directly whenever you open Wisp on it, through your iPhone when it is nearby (locked is fine) or over Wi-Fi.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if model.canOfferClearHistory {
                clearHistorySection
            }
        }
        .navigationTitle("Settings")
        .alert("History Not Cleared", isPresented: Binding(get: { clearError != nil }, set: { if !$0 { clearError = nil } })) {
            Button("OK", role: .cancel) { clearError = nil }
        } message: {
            Text(clearError ?? "")
        }
        .onAppear {
            address = model.pairing.address
            key = model.pairing.key
        }
    }

    private var clearHistorySection: some View {
        let busy = model.clearHistoryBlockedBySubmission
        return Section {
            Button(role: .destructive) {
                confirmingClear = true
            } label: {
                HStack {
                    Label("Clear History", systemImage: "trash")
                    if clearing {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(!model.isPaired || busy || clearing)
            .accessibilityIdentifier("clearHistory")
            // On the button, not the Form: iOS presents the dialog as a popover anchored to the
            // view that owns the modifier, so it points at this row.
            .confirmationDialog("Clear all history?", isPresented: $confirmingClear, titleVisibility: .visible) {
                Button("Clear History", role: .destructive) { clearHistory() }
                    .accessibilityIdentifier("confirmClearHistory")
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes every question and answer on your Mac and on every device that uses this pairing key, including this iPhone and its Apple Watch. It cannot be undone.")
            }
        } footer: {
            if busy {
                Text("Available once the question you are sending has finished uploading.")
                    .accessibilityIdentifier("clearHistoryBusyNote")
            } else {
                Text("Deletes every question and answer on your Mac and on every device that uses this pairing key.")
            }
        }
    }

    private func clearHistory() {
        clearing = true
        Task {
            do {
                try await model.clearHistory()
            } catch {
                let e = APIError.from(error)
                clearError = e.code == "history_busy"
                    ? "A question is still being solved. Try again when it finishes."
                    : (e.errorDescription ?? "The history could not be cleared.")
            }
            clearing = false
        }
    }

    private func saveAndTest() {
        model.savePairing(address: address, key: key)
        guard let client = model.client() else {
            testResult = .failure(PairingConfig.normalize(address) == nil ? .badURL(address) : .notConfigured)
            return
        }
        testing = true
        Task {
            do {
                let s = try await client.status()
                model.setStatus(s)
                testResult = .success(s)
                await model.reconcile(full: true)
            } catch {
                testResult = .failure(APIError.from(error))
            }
            testing = false
        }
    }
}
