import SwiftUI
import HightouchPush

struct ConsentView: View {
    let config: PushTestAppConfig
    @State private var profile = HightouchPush.userId != nil
    @State private var topic = ""
    @State private var version: HightouchPushConsentVersion?
    @State private var message = ""
    @State private var request: Task<Void, Never>?

    private enum Action {
        case read, prepare, write(HightouchPushSubscriptionStatus)
    }

    var body: some View {
        Form {
            Section("Preference") {
                Picker("Subject", selection: $profile) {
                    Text("Guest").tag(false)
                    Text("Profile").tag(true)
                }
                .pickerStyle(.segmented)
                if profile {
                    LabeledContent("Profile ID", value: HightouchPush.userId ?? "Identify first")
                }
                TextField("Push topic ID", text: $topic)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .disabled(request != nil)
            .onChange(of: profile) { reset() }
            .onChange(of: topic) { reset() }

            Section {
                Button("Read preference") { perform(.read) }
                if profile {
                    Button("Prepare without reading preference") { perform(.prepare) }
                }
            }
            .disabled(request != nil || topic.isEmpty || (profile && HightouchPush.userId == nil))

            if request != nil {
                ProgressView("Waiting for response…")
            } else if !message.isEmpty {
                Text(message).accessibilityIdentifier("consent.result")
            }

            Section {
                Button("Subscribe") { perform(.write(.subscribed)) }
                Button("Unsubscribe") { perform(.write(.unsubscribed)) }
            } footer: {
                Text(version == nil ? "Read or prepare a version before saving." : "This change will use the version shown or prepared above.")
            }
            .disabled(request != nil || version == nil)
        }
        .navigationTitle("Consent")
        .onDisappear {
            request?.cancel()
            request = nil
            reset()
        }
    }

    private func reset() {
        version = nil
        message = ""
    }

    private func perform(_ action: Action) {
        let displayedVersion = version
        reset()
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            let result: HightouchPushSubscriptionResult
            if profile {
                guard let pkid = HightouchPush.userId else {
                    message = "Identify a profile first."
                    return
                }
                let token: TestTokenEndpoint?
                do {
                    token = try await TestTokenEndpoint.fetch(userId: pkid, config: config)
                } catch {
                    message = "Test token request failed. Check the JWT host, TLS and profile ID."
                    return
                }
                guard !Task.isCancelled else { return }
                guard (token?.pkid ?? pkid).utf8.elementsEqual(pkid.utf8),
                      HightouchPush.userId?.utf8.elementsEqual(pkid.utf8) == true else {
                    message = "Profile changed. Identify again."
                    return
                }
                switch action {
                case .read:
                    result = await HightouchPush.getSubscription(pkid: pkid, topicId: topic, jwt: token?.jwt)
                case .prepare:
                    result = await HightouchPush.prepareSubscriptionUpdate(pkid: pkid, topicId: topic, jwt: token?.jwt)
                case .write(let status):
                    result = await HightouchPush.updateSubscription(
                        pkid: pkid, topicId: topic, status: status, version: displayedVersion, jwt: token?.jwt
                    )
                }
            } else {
                switch action {
                case .read:
                    result = await HightouchPush.getGuestSubscription(topicId: topic)
                case .write(let status):
                    result = await HightouchPush.updateGuestSubscription(
                        topicId: topic, status: status, version: displayedVersion
                    )
                case .prepare:
                    return // Only profiles support a blind update.
                }
            }
            guard !Task.isCancelled else { return }
            display(result)
        }
    }

    private func display(_ result: HightouchPushSubscriptionResult) {
        switch result {
        case .loaded(let preference), .saved(let preference):
            version = preference.version
            let label = if case .saved = result { "Saved" } else { "Loaded" }
            let pause = preference.guestPaused.map { "\nGuest paused: \($0)" } ?? ""
            message = "\(label): \(preference.status.rawValue) (\(preference.source.rawValue))\(pause)"
        case .prepared(let prepared):
            version = prepared
            message = "Version prepared. Current preference not requested."
        case .savedUnverified(let warning):
            message = "Saved unverified. No preference returned." + (warning.map { " \($0.rawValue)" } ?? "")
        case .needsVersion, .staleConsent:
            message = "\(result). Read again and confirm a new choice."
        case .indeterminate(let current):
            message = "Write outcome unknown. Not retried. Current: \(current?.status.rawValue ?? "unknown")."
        default:
            message = String(describing: result)
        }
    }
}
