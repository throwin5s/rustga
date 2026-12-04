import SwiftUI

/// The AI endpoint Discover reads a pasted thread with.
///
/// One store for the whole app so the fields in Settings are the ones Discover
/// uses, a key survives a relaunch, and the Mac and the phone read the same
/// values. The key lives in the Keychain; the endpoint and model are ordinary
/// preferences.
@MainActor
final class AISettings: ObservableObject {
    static let shared = AISettings()

    /// Written through to the defaults on every change, so editing the field in
    /// Discover and in Settings keeps the same value.
    @Published var endpoint: String {
        didSet { UserDefaults.standard.set(endpoint, forKey: Self.endpointKey) }
    }
    @Published var model: String {
        didSet { UserDefaults.standard.set(model, forKey: Self.modelKey) }
    }
    /// Empty until a key is entered; `configured` is what Discover checks.
    @Published private(set) var key: String

    private static let endpointKey = "aiEndpoint"
    private static let modelKey = "aiModel"
    private static let keyAccount = "aiKey"
    static let defaultEndpoint = "https://api.z.ai/api/paas/v4"
    static let defaultModel = "glm-4-flash"

    init() {
        endpoint = UserDefaults.standard.string(forKey: Self.endpointKey) ?? Self.defaultEndpoint
        model = UserDefaults.standard.string(forKey: Self.modelKey) ?? Self.defaultModel
        key = Secrets.value(for: Self.keyAccount)
    }

    var configured: Bool { !key.isEmpty }

    func setKey(_ value: String) {
        key = value.trimmingCharacters(in: .whitespacesAndNewlines)
        Secrets.set(key, for: Self.keyAccount)
    }

    func save() {
        UserDefaults.standard.set(endpoint, forKey: Self.endpointKey)
        UserDefaults.standard.set(model, forKey: Self.modelKey)
    }

    func reset() {
        endpoint = Self.defaultEndpoint
        model = Self.defaultModel
        setKey("")
        save()
    }
}

/// The AI fields in Settings, so Discover is not the only place they live and
/// the two screens cannot hold different values.
struct AISettingsSection: View {
    @ObservedObject private var ai = AISettings.shared
    @State private var key = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("AI recommendations")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)
            TextField("https://api.example.com/v1", text: $ai.endpoint)
            TextField("Model", text: $ai.model)
            HStack(spacing: 10) {
                SecureField(ai.configured ? "Key saved in the Keychain" : "API key", text: $key)
                Button("Save Key") {
                    ai.setKey(key)
                    key = ""
                }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if ai.configured {
                    Button("Remove", role: .destructive) { ai.setKey("") }
                }
            }
            Text(ai.configured
                 ? "Discover's “Use AI” reads a pasted thread with this endpoint. The thread is sent there; the key is kept in the Keychain."
                 : "No key yet: Discover matches titles locally, with no network call.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
