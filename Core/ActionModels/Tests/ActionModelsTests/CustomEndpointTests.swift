import XCTest
@testable import ActionModels
final class CustomEndpointTests: XCTestCase {
    func testFastOptions() {
        let flash = "deepseek-v4.1-flash"
        XCTAssertEqual(CustomEndpoint.fastOptions(model: flash, enabled: true), ["thinking": ["type": "disabled"]])
        XCTAssertEqual(CustomEndpoint.fastOptions(model: "DeepSeek-V4.1-Flash-1214", enabled: true), ["thinking": ["type": "disabled"]])
        XCTAssertTrue(CustomEndpoint.fastOptions(model: "DeepSeek-V4.1-Flash-1214", enabled: false).isEmpty)
        XCTAssertTrue(CustomEndpoint.fastOptions(model: flash, enabled: false).isEmpty)
        XCTAssertTrue(CustomEndpoint.fastOptions(model: "other", enabled: true).isEmpty)
    }
    func testNormalizes() {
        for suffix in ["", "/", "/v1", "/v1/", "/v1/chat/completions", "/v1/chat/completions/"] {
            XCTAssertEqual(CustomEndpoint.resolve("https://sample.test"+suffix)?.absoluteString,"https://sample.test/v1/chat/completions")
        }
        XCTAssertEqual(CustomEndpoint.resolve("https://demo.test:8443/api/private/")?.absoluteString, "https://demo.test:8443/api/private/chat/completions")
    }
    func testRejects() {
        for address in ["http://demo.test", "https://user@site.test", "https://a.test?key=1", "https://a.test/#b", "", "https:///"] {
            XCTAssertNil(CustomEndpoint.resolve(address))
        }
    }
}
