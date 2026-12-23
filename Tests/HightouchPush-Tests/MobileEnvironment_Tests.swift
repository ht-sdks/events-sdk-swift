import XCTest
@testable import HightouchPush

final class MobileEnvironment_Tests: XCTestCase {
    private let appId = "123e4567-e89b-42d3-a456-426614174000"

    func testSHA256OnBothPaths() {
        let vectors: [(Data, String)] = [
            (Data(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
            (Data("abc".utf8), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
            (Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8),
             "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
            (Data(UInt8.min...UInt8.max), "40aff2e9d2d8922e47afd4648e6967497158785fbd1da870e7110266bf944880")
        ]
        for (input, expected) in vectors {
            XCTAssertEqual(mobileHash(input), expected)
            XCTAssertEqual(portableMobileHash(input), expected)
        }
    }

    func testRegionalURLsAndAccountKey() throws {
        XCTAssertEqual(HightouchMobileRegion.allCases, [.awsUsEast1, .awsUsEast2])
        let east1 = try MobileEnvironment(appId: appId.uppercased(), region: .awsUsEast1)
        let east2 = try MobileEnvironment(appId: appId, region: .awsUsEast2)
        XCTAssertEqual(east1.appId, appId)
        XCTAssertEqual(east1.region.rawValue, "aws-us-east-1")
        XCTAssertEqual(east2.region.rawValue, "aws-us-east-2")
        XCTAssertEqual(east1.baseURL.absoluteString, "https://api.us-east-1.hightouch.com/v1/mobile")
        XCTAssertEqual(east2.baseURL.absoluteString, "https://api.us-east-2.hightouch.com/v1/mobile")
        XCTAssertEqual(east1.key, "17cce0930c417de07be7fb67881c1459")
        XCTAssertNotEqual(east1.key, east2.key)
        XCTAssertNotEqual(east1.key, try MobileEnvironment(appId: UUID().uuidString, region: .awsUsEast1).key)
        let equivalent = try MobileEnvironment(appId: appId, region: .awsUsEast1,
            override: URL(string: "HTTPS://API.US-EAST-1.HIGHTOUCH.COM:443/v1/mobile/")!)
        XCTAssertEqual(east1, equivalent)
    }

    func testOverrideIsIsolatedAndRoundTrips() throws {
        let production = try MobileEnvironment(appId: appId, region: .awsUsEast1)
        for host in ["hightouch.com", "hightouch.dev", "qa.hightouch.com",
                     "cep-inapp-gateway.local.hightouch.dev", "qa.hightouch.dev:8443"] {
            let base = "https://\(host)/v1/mobile"
            let qa = try MobileEnvironment(appId: appId, region: .awsUsEast1, override: URL(string: base + "/")!)
            XCTAssertEqual(qa.baseURL.absoluteString, base)
            XCTAssertNotEqual(qa.key, production.key)
            let encoded = try JSONEncoder().encode(qa)
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: encoded),
                           ["appId": appId, "region": "aws-us-east-1", "baseURL": base])
            XCTAssertEqual(try JSONDecoder().decode(MobileEnvironment.self, from: encoded), qa)
        }
    }

    func testInvalidAppCannotBeRescuedByOverride() {
        let url = URL(string: "https://qa.hightouch.dev/v1/mobile")!
        for id in ["", "not-an-id", " \(appId)", "\(appId)\n", appId.replacingOccurrences(of: "-", with: "")] {
            XCTAssertThrowsError(try MobileEnvironment(appId: id, region: .awsUsEast1, override: url))
        }
    }

    func testUnknownRegionsFailParsingAndStoredEnvironmentDecoding() throws {
        for region in ["", "us-east-1", "aws-us-west-1", "AWS-US-EAST-1"] {
            XCTAssertNil(HightouchMobileRegion(rawValue: region))
            let stored = ["appId": appId, "region": region, "baseURL": "https://qa.hightouch.dev/v1/mobile"]
            let data = try JSONEncoder().encode(stored)
            XCTAssertThrowsError(try JSONDecoder().decode(MobileEnvironment.self, from: data))
        }
    }

    func testInvalidOverrides() {
        let base = "https://hightouch.com/v1/mobile"
        for candidate in [
            "http://hightouch.com/v1/mobile", "/v1/mobile", "https://localhost/v1/mobile",
            "https://evilhightouch.dev/v1/mobile", "https://hightouch.com.example.org/v1/mobile",
            "https://bad..hightouch.dev/v1/mobile", "https://qa.hightouch.com:65536/v1/mobile",
            "https://user@hightouch.com/v1/mobile", "https://user:password@qa.hightouch.dev/v1/mobile",
            "https://hightouch.com/v1/Mobile", "https://hightouch.com/v1/%6dobile",
            "https://hightouch.com/v1/other/../mobile", "https://hightouch.com/",
            base + "//", base + "/devices", base + "?", base + "?qa=1", base + "#", base + "#fragment"
        ] {
            // Some Foundation versions reject malformed authorities at URL creation.
            guard let url = URL(string: candidate) else { continue }
            XCTAssertThrowsError(try MobileEnvironment(appId: appId, region: .awsUsEast1, override: url), candidate)
        }
    }

    func testDecodeRevalidatesStoredDestinationAndDerivesAccountKey() throws {
        let environment = try MobileEnvironment(appId: appId, region: .awsUsEast1)
        var values = ["appId": appId, "region": environment.region.rawValue,
                      "baseURL": environment.baseURL.absoluteString, "key": "ignored"]
        func decode() throws -> MobileEnvironment {
            try JSONDecoder().decode(MobileEnvironment.self, from: JSONEncoder().encode(values))
        }
        XCTAssertEqual(try decode(), environment)
        for (field, invalid) in ["appId": "bad", "region": "unknown", "baseURL": "https://example.org/v1/mobile"] {
            let good = values[field]
            values[field] = invalid
            XCTAssertThrowsError(try decode())
            values[field] = nil
            XCTAssertThrowsError(try decode())
            values[field] = good
        }
    }
}
