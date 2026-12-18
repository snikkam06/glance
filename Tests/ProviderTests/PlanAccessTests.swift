import XCTest

@testable import Providers

final class PlanAccessTests: XCTestCase {
    func testRotationAndDestination() throws {
        let access = PlanAccess()
        let ref = PlanAccess.reference
        let endpoint = ResponsesSocket.endpoint
        XCTAssertThrowsError(try access.bearer(ref, url: endpoint))
        access.replace("first", until: .distantFuture)
        XCTAssertEqual(try access.bearer(ref, url: endpoint), "first")
        XCTAssertThrowsError(try access.bearer(ref, url: URL(string: "https://example.org/v1/responses")))
        access.replace("next", until: .distantFuture)
        XCTAssertEqual(try access.bearer(ref, url: URL(string: "https://api.openai.com/v1/responses")), "next")
        access.replace("expired", until: .distantPast)
        XCTAssertThrowsError(try access.bearer(ref, url: endpoint))
    }

    func testPlanCheckPayload() throws {
        let config = ProviderConfig(model: "gpt-6.1-terra", apiKey: PlanAccess.reference)
        let body = try OpenAIResponsesClient(config: config).body(VisionMarker.random().request())
        XCTAssertEqual(body["service_tier"] as? String, "priority")
        XCTAssertNil(body["max_output_tokens"])
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["store"] as? Bool, false)
    }

    func testLocalOnly() {
        let input = LocalSpeech.request(hints: ["Finder"])
        XCTAssertTrue(input.requiresOnDeviceRecognition)
        XCTAssertTrue(input.shouldReportPartialResults)
        XCTAssertEqual(input.contextualStrings, ["Finder"])
    }
}
