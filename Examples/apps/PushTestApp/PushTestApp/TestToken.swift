import Foundation

/// This belongs to the test app, not to the SDK. Only the test backend signs tokens.
struct TestToken: Decodable {
    let pkid: String
    let jwt: String

    private struct Request: Encodable {
        let userId: String
        let appId: String
    }

    static func fetch(userId: String, config: PushTestAppConfig) async throws -> Self? {
        guard config.fetchesJWT else { return nil }
        guard let url = URL(string: "https://\(config.jwtHost)/push/jwt") else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Request(userId: userId, appId: config.appId.lowercased()))

        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request, delegate: NoRedirects())
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let token = try JSONDecoder().decode(Self.self, from: data)
        guard !token.pkid.isEmpty, !token.jwt.isEmpty else { throw URLError(.cannotParseResponse) }
        return token
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
