import Foundation
#if canImport(Security)
import Security
#endif

/// A new secret always gets a fresh device ID. The record uses the ID to
/// identify this installation within its environment, never to authenticate it.
struct InstallationCredential: Codable, Equatable, Sendable, CustomStringConvertible {
    let v: Int
    let deviceId: String
    let secret: String
    let createdAt: Date

    var description: String { "InstallationCredential(<redacted>)" }

    init(deviceId: String, secret: String, createdAt: Date = Date()) {
        self.v = 1
        self.deviceId = deviceId
        self.secret = secret
        self.createdAt = createdAt
    }

    static func mint() throws -> Self {
        #if canImport(Security)
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw InstallationStoreError.randomGenerationFailed
        }
        #else
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        #endif
        return Self(deviceId: UUID().uuidString.lowercased(), secret: encodeSecret(Data(bytes)))
    }

    private static func encodeSecret(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        v = try values.decode(Int.self, forKey: .v)
        deviceId = try values.decode(String.self, forKey: .deviceId)
        secret = try values.decode(String.self, forKey: .secret)
        createdAt = try values.decode(Date.self, forKey: .createdAt)

        let base64 = secret.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/") + "="
        guard v == 1,
              let id = UUID(uuidString: deviceId), id.uuidString.lowercased() == deviceId, isUUIDv4(id),
              secret.utf8.count == 43, let data = Data(base64Encoded: base64),
              data.count == 32, Self.encodeSecret(data) == secret else {
            throw InstallationStoreError.corrupt
        }
    }

    static func decodeStored(_ data: Data) throws -> Self {
        do {
            return try JSONDecoder().decode(Self.self, from: data)
        } catch {
            // Never propagate decoding diagnostics containing credential data.
            throw InstallationStoreError.corrupt
        }
    }
}
