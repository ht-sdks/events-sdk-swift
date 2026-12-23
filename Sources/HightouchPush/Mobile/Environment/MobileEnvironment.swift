import Foundation

/// The Hightouch region serving the app's Mobile API, independent of the events host.
/// Reject unknown configured values instead of treating a failed parse as legacy mode.
public enum HightouchMobileRegion: String, Codable, CaseIterable, Hashable, Sendable {
    case awsUsEast1 = "aws-us-east-1"
    case awsUsEast2 = "aws-us-east-2"
}

struct MobileEnvironment: Codable, Equatable, Sendable {
    enum ValidationError: Error {
        case invalidAppId, invalidBaseURL
    }

    let appId: String
    let region: HightouchMobileRegion
    let baseURL: URL
    let key: String

    init(appId: String, region: HightouchMobileRegion, override: URL? = nil) throws {
        guard let uuid = UUID(uuidString: appId), uuid.uuidString == appId.uppercased() else {
            throw ValidationError.invalidAppId
        }
        let regionalHost: String
        switch region {
        case .awsUsEast1: regionalHost = "api.us-east-1.hightouch.com"
        case .awsUsEast2: regionalHost = "api.us-east-2.hightouch.com"
        }
        self.appId = uuid.uuidString.lowercased()
        self.region = region
        self.baseURL = try Self.canonicalURL(override ?? URL(string: "https://\(regionalHost)/v1/mobile")!)
        let namespace = "\(self.appId)\n\(baseURL.absoluteString)"
        self.key = String(mobileHash(Data(namespace.utf8)).prefix(32))
    }

    private static func canonicalURL(_ url: URL) throws -> URL {
        guard url.baseURL == nil,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/v1/mobile" || parts.percentEncodedPath == "/v1/mobile/",
              let host = parts.percentEncodedHost?.lowercased(),
              host == "hightouch.com" || host.hasSuffix(".hightouch.com")
                || host == "hightouch.dev" || host.hasSuffix(".hightouch.dev"),
              host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
                      && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }) else {
            throw ValidationError.invalidBaseURL
        }
        // Foundation reports nil for an overflowing port as well as an absent port.
        // Require the authority to round trip before normalizing the default port.
        let port = parts.port.map { ":\($0)" } ?? ""
        guard (1...65535).contains(parts.port ?? 443),
              url.absoluteString.lowercased() == "https://\(host)\(port)\(parts.percentEncodedPath)",
              let result = URL(string: "https://\(host)\(parts.port == 443 ? "" : port)/v1/mobile") else {
            throw ValidationError.invalidBaseURL
        }
        return result
    }

    // Stored environments may be used for decommissioning without a live configuration.
    // Validate the destination again and derive the account key; never trust a stored key.
    private enum CodingKeys: String, CodingKey { case appId, region, baseURL }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(appId: values.decode(String.self, forKey: .appId),
                      region: values.decode(HightouchMobileRegion.self, forKey: .region),
                      override: values.decode(URL.self, forKey: .baseURL))
    }
}
