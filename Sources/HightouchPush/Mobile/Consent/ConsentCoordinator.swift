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
    typealias Send = (MobileRequest, String?, @escaping (MobileResponse) -> Void) -> Void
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

        var isWrite: Bool { request.operation == .guestWrite || request.operation == .profileWrite }

        func build() throws -> MobileRequest {
            var fields: [String: Any] = ["topicId": binding.topicId]
            let read: MobileOperation
            switch binding.subject {
            case .guest(let deviceId, let linkVersion):
                fields["deviceId"] = deviceId
                fields["expectedLinkVersion"] = linkVersion
                read = .guestRead
            case .profile:
                fields["profileId"] = request.pkid
                if request.intentOnly && !rereading { fields["intentOnly"] = true }
                read = .profileRead
            }
            if isWrite && !rereading {
                fields["expectedConsentVersion"] = request.version?.value
                fields["consentStatus"] = request.status?.rawValue
            }
            return try MobileRequest(operation: rereading ? read : request.operation, fields: fields)
        }
    }

    private var queues: [ConsentBinding: [Call]] = [:]
    private var versions = ConsentVersions()

    func invalidate() {
        let cancelled = queues.values
        queues.removeAll()
        versions = ConsentVersions()
        for queue in cancelled {
            for call in queue { call.completion(.superseded) }
        }
    }

    func submit(_ request: ConsentRequest, context: ConsentContext, send: @escaping Send,
                completion: @escaping Completion) {
        let subject: ConsentBinding.Subject
        switch request.operation {
        case .guestRead, .guestWrite:
            guard context.sessionId == nil, let link = context.guestLinkVersion else {
                return completion(.notGuest)
            }
            subject = .guest(deviceId: context.deviceId, linkVersion: link)
        case .profileRead, .profileWrite:
            guard let pkid = request.pkid else { return completion(.rejected("invalid_request")) }
            subject = .profile(Data(pkid.utf8))
        default:
            return completion(.rejected("invalid_request"))
        }
        let binding = ConsentBinding(environmentKey: context.environmentKey, sessionId: context.sessionId,
                                     generation: context.generation, subject: subject,
                                     topicId: request.topicId.lowercased())
        let call = Call(request, binding: binding, now: context.now, send: send, completion: completion)
        call.competingWrite = call.isWrite && queues[binding]?.contains(where: \.isWrite) == true
        queues[binding, default: []].append(call)
        if queues[binding]?.first === call { start(call) }
    }

    private func start(_ call: Call) {
        if call.competingWrite { return finish(call, .needsVersion(.invalidated)) }
        if call.isWrite && call.request.version?.value.isEmpty != false {
            return finish(call, .needsVersion(.missing))
        }
        let request: MobileRequest
        do {
            request = try call.build()
        } catch MobileRequestError.payloadTooLarge {
            return finish(call, .rejected("payload_too_large"))
        } catch {
            return finish(call, .rejected("invalid_request"))
        }
        if call.isWrite, let version = call.request.version,
           let reason = versions.beginWrite(version, for: call.binding, now: call.now) {
            return finish(call, .needsVersion(reason))
        }
        send(request, for: call)
    }

    private func send(_ request: MobileRequest, for call: Call) {
        let rereading = call.rereading
        // A refresh or setter may have replaced the original JWT while the PUT
        // was in flight. The follow-up read uses the engine's same scoped cache.
        let profile = request.operation == .profileRead || request.operation == .profileWrite
        let jwt = profile && !rereading ? call.request.jwt : nil
        call.send(request, jwt) { [weak self, weak call] response in
            guard let self, let call, self.queues[call.binding]?.first === call,
                  call.rereading == rereading else { return }
            if rereading {
                let current: HightouchPushSubscription?
                if case .success(let envelope) = response {
                    current = self.subscription(envelope, for: call)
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
            if status == 0 { return finish(call, Self.localRejection(code)) }
            if code == "superseded" { return finish(call, .superseded) }
            let paused = ["operation_paused", "policy_unavailable", "verification_unavailable"]
            if status == 429 || (status == 503 && paused.contains(code)) {
                return finish(call, .deferred(code))
            }
            if status >= 500 { return ambiguous(call) }
            if status == 409 && (code == "stale_consent" || code == "stale_link") {
                if let version = call.request.version { versions.consume(version) }
                return finish(call, code == "stale_consent" ? .staleConsent : .notGuest)
            }
            if (status == 401 || status == 403), let error = HightouchPushJWTError(rawValue: code) {
                return finish(call, .authenticationFailed(error))
            }
            finish(call, .rejected(code))
        case .ambiguous:
            ambiguous(call)
        case .success(let envelope):
            if call.isWrite, let version = call.request.version { versions.consume(version) }
            if envelope.outcome == "accepted" {
                if call.request.intentOnly, let value = envelope.data["consentVersion"] as? String, !value.isEmpty {
                    return finish(call, .prepared(versions.issue(value, for: call.binding, now: call.now)))
                }
                if call.request.operation == .profileWrite && envelope.data.isEmpty {
                    let warning = envelope.warning.flatMap(HightouchPushJWTError.init(rawValue:))
                    return finish(call, .savedUnverified(warning: warning))
                }
            }
            guard !call.request.intentOnly, let subscription = subscription(envelope, for: call) else {
                return ambiguous(call)
            }
            finish(call, call.isWrite ? .saved(subscription) : .loaded(subscription))
        }
    }

    private func subscription(_ envelope: MobileEnvelope, for call: Call) -> HightouchPushSubscription? {
        let data = envelope.data
        guard envelope.outcome == "unchanged" || envelope.outcome == "applied",
              let topicId = data["topicId"] as? String, topicId == call.binding.topicId,
              let statusValue = data["consentStatus"] as? String,
              let status = HightouchPushSubscriptionStatus(rawValue: statusValue),
              let sourceValue = data["source"] as? String,
              let source = HightouchPushSubscription.Source(rawValue: sourceValue),
              let value = data["consentVersion"] as? String, !value.isEmpty else { return nil }
        var paused: Bool?
        if case .guest = call.binding.subject, let flag = data["guestPaused"] {
            guard MobileRequest.isBoolean(flag) else { return nil }
            paused = flag as? Bool
        }
        let version = versions.issue(value, for: call.binding, now: call.now)
        return HightouchPushSubscription(topicId: topicId, status: status, source: source,
                                         guestPaused: paused, version: version)
    }

    private func ambiguous(_ call: Call) {
        guard call.isWrite, let version = call.request.version else {
            return finish(call, .deferred("ambiguous"))
        }
        versions.consume(version)
        // Consent has no receipt. Ask for current state once, never repeat the PUT.
        call.rereading = true
        guard let read = try? call.build() else { return finish(call, .indeterminate(current: nil)) }
        send(read, for: call)
    }

    private func finish(_ call: Call, _ result: HightouchPushSubscriptionResult) {
        queues[call.binding]?.removeFirst()
        let next = queues[call.binding]?.first
        if next == nil { queues[call.binding] = nil }
        call.completion(result)
        if let next, queues[call.binding]?.first === next { start(next) }
    }
}
