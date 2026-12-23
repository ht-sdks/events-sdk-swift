import SwiftUI
import HightouchPush

struct ConsentView: View {
    let config: PushTestAppConfig
    @State private var profile = HightouchPush.userId != nil
    @State private var topic = ""
    @State private var choice: HightouchPushSubscriptionChoice?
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
                Text(choice == nil ? "Read or prepare before saving." : "This change will use the version from that response.")
            }
            .disabled(request != nil || choice == nil)
        }
        .navigationTitle("Consent")
        .onDisappear {
            request?.cancel()
            request = nil
            reset()
        }
    }

    private func reset() {
        choice = nil
        message = ""
    }

    private func perform(_ action: Action) {
        let displayedChoice = choice
        reset()
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            let result: HightouchPushSubscriptionResult
            if profile {
                guard let pkid = HightouchPush.userId else {
                    message = "Identify a profile first."
                    return
                }
                let token: TestToken?
                do {
                    token = try await TestToken.fetch(userId: pkid, config: config)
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
                    result = await HightouchPush.getSubscription(profileId: pkid, topicId: topic, jwt: token?.jwt)
                case .prepare:
                    result = await HightouchPush.prepareSubscriptionUpdate(profileId: pkid, topicId: topic, jwt: token?.jwt)
                case .write(let status):
                    guard let displayedChoice, displayedChoice.profileId?.utf8.elementsEqual(pkid.utf8) == true else {
                        message = "Profile changed. Read or prepare the choice again."
                        return
                    }
                    result = await HightouchPush.updateSubscription(displayedChoice, status: status, jwt: token?.jwt)
                }
            } else {
                switch action {
                case .read:
                    result = await HightouchPush.getGuestSubscription(topicId: topic)
                case .write(let status):
                    guard let displayedChoice else { return }
                    result = await HightouchPush.updateGuestSubscription(displayedChoice, status: status)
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
            choice = preference.choice
            let label = if case .saved = result { "Saved" } else { "Loaded" }
            message = "\(label): \(preference.status.rawValue) (\(preference.source.rawValue))"
        case .prepared(let prepared):
            choice = prepared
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
