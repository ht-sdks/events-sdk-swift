import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if os(iOS) || targetEnvironment(macCatalyst)
import UIKit
#endif

protocol MobileCancellable {
    func cancel()
}

protocol MobileSending {
    /// Delivery is asynchronous, including local failures. The client uses its serial
    /// completion queue; callers must dispatch back to their own state owner.
    /// Cancelling does not suppress completion or prove the request didn't commit.
    @discardableResult
    func send(_ request: MobileRequest, environment: MobileEnvironment, credential: InstallationCredential,
              jwt: String?, completion: @escaping @Sendable (MobileResponse) -> Void) -> MobileCancellable
}

extension URLSessionTask: MobileCancellable {}

private struct UnsentRequest: MobileCancellable {
    func cancel() {}
}

/// A separate delegate avoids a session → client → session retain cycle.
final class MobileRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class MobileAPIClient: MobileSending {
    private let session: URLSession
    private let completionQueue = DispatchQueue(label: "com.hightouch.push.mobile.completion")

    init(protocolClasses: [AnyClass]? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 60
        if let protocolClasses { configuration.protocolClasses = protocolClasses }
        session = URLSession(configuration: configuration, delegate: MobileRedirectDelegate(), delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    @discardableResult
    func send(_ request: MobileRequest, environment: MobileEnvironment, credential: InstallationCredential,
              jwt: String?, completion: @escaping @Sendable (MobileResponse) -> Void) -> MobileCancellable {
        let wire: URLRequest
        do {
            guard !Bundle.main.bundlePath.hasSuffix(".appex") else { throw MobileRequestError.invalidRequest }
            wire = try request.urlRequest(environment: environment, credential: credential, jwt: jwt)
        } catch {
            let failure: MobileResponse = (error as? MobileRequestError) == .invalidJWT
                ? .failure(code: "jwt_invalid", status: 401, retryAfter: nil)
                : .failure(code: "invalid_request", status: 400, retryAfter: nil)
            completionQueue.async { completion(failure) }
            return UnsentRequest()
        }

        #if os(iOS) || targetEnvironment(macCatalyst)
        let background = request.operation.isLifecycleWrite ? MobileBackgroundTask() : nil
        #endif
        let expected = MobileResponse.Expectation(request, deviceId: credential.deviceId)
        let task = session.dataTask(with: wire) { [completionQueue] data, response, error in
            let result = MobileResponse.decode(data, response: response, error: error, expecting: expected)
            completionQueue.async {
                completion(result)
                #if os(iOS) || targetEnvironment(macCatalyst)
                if let background { DispatchQueue.main.async { background.end() } }
                #endif
            }
        }
        #if os(iOS) || targetEnvironment(macCatalyst)
        if let background {
            DispatchQueue.main.async { background.start(task) }
            return task
        }
        #endif
        task.resume()
        return task
    }
}

#if os(iOS) || targetEnvironment(macCatalyst)
@MainActor
private final class MobileBackgroundTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    nonisolated init() {}

    func start(_ task: URLSessionTask) {
        // The engine may have preempted this write while main was busy.
        guard task.state == .suspended else { return }
        identifier = UIApplication.shared.beginBackgroundTask(withName: "HightouchPush.Mobile") { [weak self, weak task] in
            task?.cancel()
            // UIKit invokes expiration on main. End synchronously before returning;
            // URLSession still delivers exactly one completion, normally ambiguous.
            self?.end()
        }
        task.resume()
    }

    func end() {
        guard identifier != .invalid else { return }
        let previous = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(previous)
    }
}
#endif
