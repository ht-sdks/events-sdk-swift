import Foundation

struct ConsentContext {
    let environmentKey: String
    let sessionId: String?
    let generation: String
    let deviceId: String
    let guestLinkVersion: Int?
    let now: Date
}

/// Runs on the engine queue. The engine owns the network slot, gates and JWT refresh.
/// Reads queue behind a write too: a late read must not reissue a pre-write version.
final class ConsentCoordinator {
    typealias Send = (MobileRequest, ConsentRequest, @escaping (MobileResponse) -> Void) -> Void
    typealias Completion = (HightouchPushSubscriptionResult) -> Void

    private final class Call {
        let request: ConsentRequest
        let binding: ConsentBinding
        let now: Date
        let send: Send
        let completion: Completion
        var rereading = false
        var competingWrite = false

        init(_ request: ConsentRequest, binding: ConsentBinding, now: Date,
             send: @escaping Send, completion: @escaping Completion) {
            self.request = request
            self.binding = binding
            self.now = now
            self.send = send
            self.completion = completion
        }

        var isWrite: Bool { request.version != nil }
    }

    private var queues: [ConsentBinding: [Call]] = [:]
    private var epoch = UUID()

    func invalidate() {
        let cancelled = queues.values
        queues.removeAll()
        epoch = UUID()
        for queue in cancelled {
            for call in queue { call.completion(.superseded) }
        }
    }

    func submit(_ request: ConsentRequest, context: ConsentContext, send: @escaping Send,
                completion: @escaping Completion) {
        let subject: ConsentBinding.Subject
        if let profileId = request.profileId {
            subject = .profile(Data(profileId.utf8))
        } else {
            guard context.sessionId == nil, let link = context.guestLinkVersion else {
                return completion(.notGuest)
            }
            subject = .guest(deviceId: context.deviceId, linkVersion: link)
        }
        let binding = ConsentBinding(epoch: epoch, environmentKey: context.environmentKey, sessionId: context.sessionId,
                                     generation: context.generation, subject: subject,
                                     topicId: request.topicId.lowercased())
        let call = Call(request, binding: binding, now: context.now, send: send, completion: completion)
        call.competingWrite = call.isWrite && queues[binding]?.contains(where: \.isWrite) == true
        queues[binding, default: []].append(call)
        if queues[binding]?.first === call { start(call) }
    }

    private func start(_ call: Call) {
        if call.competingWrite { return finish(call, .needsVersion(.invalidated)) }
        if call.request.version?.value.isEmpty == true {
            return finish(call, .needsVersion(.missing))
        }
        let request: MobileRequest
        do {
            request = try call.request.wire(for: call.binding)
        } catch MobileRequestError.payloadTooLarge {
            return finish(call, .rejected("payload_too_large"))
        } catch {
            return finish(call, .rejected("invalid_request"))
        }
        if let reason = call.request.version?.beginWrite(for: call.binding, now: call.now) {
            return finish(call, .needsVersion(reason))
        }
        send(request, input: call.request, for: call)
    }

    private func send(_ request: MobileRequest, input: ConsentRequest, for call: Call) {
        let rereading = call.rereading
        call.send(request, input) { [weak self, weak call] response in
            guard let self, let call, self.queues[call.binding]?.first === call,
                  call.rereading == rereading else { return }
            if rereading {
                let current: HightouchPushSubscription?
                if case .success(let envelope) = response, case .preference(let preference) = envelope.payload {
                    current = self.subscription(preference, for: call)
                } else {
                    current = nil
                }
                return self.finish(call, .indeterminate(current: current))
            }
            self.receive(response, for: call)
        }
    }

    // Status zero is reserved for refusals before transport. Unlike an HTTP
    // conflict, a local refusal cannot have spent the submitted version.
    static func localRejection(_ code: String) -> HightouchPushSubscriptionResult {
        if let reason = HightouchPushUnavailableReason(rawValue: code) { return .unavailable(reason) }
        switch code {
        case "not_guest": return .notGuest
        case "unlinking", "registration_required", "evidence_pending": return .deferred(code)
        default: return .rejected(code)
        }
    }

    private func receive(_ response: MobileResponse, for call: Call) {
        switch response {
        case .failure(let code, let status, _):
            let service = MobileFailureCode(rawValue: code)
            let auth = HightouchPushJWTError(rawValue: code)
            if code == "superseded" { return finish(call, .superseded) }
            if status == 0 { return finish(call, Self.localRejection(code)) }
            if status == 429 || (status == 503 && (service == .policyUnavailable || auth == .verificationUnavailable)) {
                return finish(call, .deferred(code))
            }
            if status >= 500 { return ambiguous(call) }
            if status == 409 && (service == .staleConsent || service == .staleLink) {
                call.request.version?.consume()
                return finish(call, service == .staleConsent ? .staleConsent : .notGuest)
            }
            if (status == 401 || status == 403), let error = auth {
                return finish(call, .authenticationFailed(error))
            }
            finish(call, .rejected(code))
        case .ambiguous:
            ambiguous(call)
        case .success(let envelope):
            call.request.version?.consume()
            switch envelope.payload {
            case .prepared(let value):
                finish(call, .prepared(.init(value, for: call.binding, now: call.now)))
            case .acceptedBlind:
                finish(call, .savedUnverified(warning: envelope.warning))
            case .preference(let preference):
                let value = subscription(preference, for: call)
                finish(call, call.isWrite ? .saved(value) : .loaded(value))
            case .snapshot, .revoked:
                ambiguous(call)
            }
        }
    }

    private func subscription(_ preference: ConsentPreference, for call: Call) -> HightouchPushSubscription {
        HightouchPushSubscription(status: preference.status, source: preference.source,
                                  choice: .init(preference.version, for: call.binding, now: call.now))
    }

    private func ambiguous(_ call: Call) {
        guard let version = call.request.version else {
            return finish(call, .deferred("ambiguous"))
        }
        version.consume()
        // Consent has no receipt. Ask for current state once, never repeat the PUT.
        call.rereading = true
        let input = call.request.reread
        guard let read = try? input.wire(for: call.binding) else { return finish(call, .indeterminate(current: nil)) }
        send(read, input: input, for: call)
    }

    private func finish(_ call: Call, _ result: HightouchPushSubscriptionResult) {
        queues[call.binding]?.removeFirst()
        let next = queues[call.binding]?.first
        if next == nil { queues[call.binding] = nil }
        call.completion(result)
        if let next, queues[call.binding]?.first === next { start(next) }
    }
}
