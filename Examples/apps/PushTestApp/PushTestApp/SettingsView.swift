import SwiftUI
import HightouchPush

struct PushTestAppConfig {
    enum Region: Hashable {
        case legacy
        case mobile(HightouchMobileRegion)
        case unsupported(String)
    }

    var writeKey = ""
    var apiHost = ""
    var appId = ""
    var region: Region = .legacy
    var mobileHost = ""
    var messagesHost = ""
    var jwtHost = ""
    var autoClearBadge = false

    var fetchesJWT: Bool {
        guard case .mobile = region else { return false }
        return !jwtHost.isEmpty
    }

    private var regionValue: String {
        get {
            switch region {
            case .legacy: return ""
            case .mobile(let region): return region.rawValue
            case .unsupported(let value): return value
            }
        }
        set {
            if newValue.isEmpty {
                region = .legacy
            } else if let value = HightouchMobileRegion(rawValue: newValue) {
                region = .mobile(value)
            } else {
                region = .unsupported(newValue)
            }
        }
    }

    private static let fields: [(WritableKeyPath<Self, String>, String, String)] = [
        (\.writeKey, "ht_write_key", "HightouchWriteKey"),
        (\.apiHost, "ht_api_host", "HightouchApiHost"),
        (\.appId, "ht_app_id", "HightouchAppId"),
        (\.regionValue, "ht_mobile_region", "HightouchMobileRegion"),
        (\.mobileHost, "ht_mobile_host", "HightouchMobileBaseURLHost"),
        (\.messagesHost, "ht_messages_host", "HightouchMessagesHost"),
        (\.jwtHost, "ht_jwt_host", "HightouchJWTHost")
    ]
    private static let badgeKey = "ht_auto_clear_badge_on_foreground"

    init(useOverrides: Bool = true) {
        for (field, key, plist) in Self.fields {
            // An explicitly cleared override selects the SDK default, even after relaunch.
            let saved = useOverrides ? UserDefaults.standard.string(forKey: key) : nil
            self[keyPath: field] = saved ?? Bundle.main.object(forInfoDictionaryKey: plist) as? String ?? ""
        }
        autoClearBadge = useOverrides && UserDefaults.standard.bool(forKey: Self.badgeKey)
    }

    func save() {
        let defaults = Self(useOverrides: false)
        for (field, key, _) in Self.fields {
            let value = self[keyPath: field]
            UserDefaults.standard.set(value == defaults[keyPath: field] ? nil : value, forKey: key)
        }
        UserDefaults.standard.set(autoClearBadge, forKey: Self.badgeKey)
    }

    var validationError: String? {
        if writeKey.isEmpty || appId.isEmpty { return "Enter a write key and app ID." }
        if Self.fields.contains(where: { self[keyPath: $0.0].contains(where: \.isWhitespace) }) {
            return "Remove spaces from configuration values."
        }
        switch region {
        case .unsupported:
            return "Choose a supported Mobile region."
        case .mobile:
            if UUID(uuidString: appId) == nil { return "Mobile requires a UUID app ID." }
        case .legacy:
            if !mobileHost.isEmpty { return "Choose a Mobile region or clear the Mobile host." }
        }
        for host in [mobileHost, messagesHost, jwtHost] where !host.isEmpty {
            guard let url = URL(string: "https://\(host)"), url.host == host, !host.hasPrefix("localhost") else {
                return "Use bare HTTPS hostnames, without schemes, ports or paths."
            }
        }
        if !mobileHost.isEmpty && !["hightouch.dev", "hightouch.com"].contains(where: {
            mobileHost == $0 || mobileHost.hasSuffix("." + $0)
        }) {
            return "Use a Hightouch Mobile host, e.g. cep-inapp-gateway.local.hightouch.dev."
        }
        return nil
    }
}

struct SettingsView: View {
    @EnvironmentObject private var session: TestSession
    @Environment(\.dismiss) private var dismiss
    @State private var config = PushTestAppConfig()

    var body: some View {
        NavigationStack {
            Form {
                Section("Events") {
                    field("Write key", text: $config.writeKey, prompt: "Required")
                    field("Events API host", text: $config.apiHost, prompt: "SDK default")
                }
                Section {
                    field("App ID", text: $config.appId, prompt: "UUID")
                    Picker("Mobile region", selection: $config.region) {
                        Text("Legacy").tag(PushTestAppConfig.Region.legacy)
                        ForEach(HightouchMobileRegion.allCases, id: \.rawValue) { region in
                            Text(region.rawValue).tag(PushTestAppConfig.Region.mobile(region))
                        }
                        if case .unsupported = config.region {
                            Text("Unsupported region").tag(config.region)
                        }
                    }
                    field("Mobile base URL host", text: $config.mobileHost, prompt: "Regional endpoint")
                    field("Messages host", text: $config.messagesHost, prompt: "SDK default")
                    field("Test JWT host", text: $config.jwtHost, prompt: "Skip JWT fetch")
                } header: {
                    Text("Push & messages")
                } footer: {
                    Text("Use bare hosts. Blank Mobile and messages hosts use SDK defaults. Blank JWT host skips token requests. Changing Mobile environments retires the old installation.")
                }
                Toggle("Auto-clear badge on foreground", isOn: $config.autoClearBadge)
                Section {
                    Button("Save & Connect") {
                        config.save()
                        session.initialize(config)
                        dismiss()
                    }
                    .disabled(config.validationError != nil)
                    Button("Reset to Defaults") { config = PushTestAppConfig(useOverrides: false) }
                } footer: {
                    if let error = config.validationError { Text(error) }
                }
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .navigationTitle("Configuration")
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text, prompt: Text(prompt))
        }
    }
}
