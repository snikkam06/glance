import Providers
import XCTest
import SkySteerCore
@testable import LiveBrain

/// What a request carries, and what is left of a failed one. Answers come from a stub inside the process.
@MainActor final class RequestTests: XCTestCase {
    private static let secret = "sk-live-SECRET and the user's task"

    override func setUp() async throws { TierMemory.reset() }
    override func tearDown() async throws { TierMemory.reset() }

    private func tier(_ options: LiveOptions) -> String? {
        LiveAPI.body(options: options, history: [], words: nil, frame: makeFrame(id: 1))["service_tier"] as? String
    }

    func testRequestedAndReportedSpeeds() {
        for speed in ServiceSpeed.allCases {
            let options = LiveOptions(config: ProviderConfig(model: "test", speed: speed))
            XCTAssertEqual(tier(options), speed.rawValue)
            XCTAssertEqual(ServiceSpeed.reported(speed.rawValue), speed.label)
        }
        TierMemory.markUnsupported(TierMemory.key(host: "api.openai.com", model: "test", tier: "ultrafast"))
        XCTAssertEqual(tier(LiveOptions(model: "test")), "fast")
        let plan = ProviderConfig(model: "test", apiKey: PlanAccess.reference, speed: .fast)
        XCTAssertEqual(tier(LiveOptions(config: plan)), "priority")
        XCTAssertEqual(ServiceSpeed.reported("priority"), "Fast")
        XCTAssertEqual(ServiceSpeed.reported(nil), "Unreported")
    }

    func testTheFastTierIsDroppedOnlyWhereItWasRefused() {
        let options = LiveOptions(model: "gpt-a")
        XCTAssertEqual(tier(options), "fast")
        TierMemory.markUnsupported(TierMemory.key(host: "api.openai.com", model: "gpt-a"))
        XCTAssertNil(tier(options))
        XCTAssertEqual(tier(LiveOptions(model: "gpt-b")), "fast")
        var elsewhere = options
        elsewhere.baseURL = "https://example.com/v1"
        XCTAssertEqual(tier(elsewhere), "fast")
    }

    private func fail(_ answer: StubAnswer) async -> LabEvent? {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration: configuration), events = Collector()
        StubProtocol.answer = answer
        let brain = LiveBrain(options: LiveOptions(), key: "k", frames: FakeFrames(makeFrame(id: 1)), desktop: FakeDesktop(),
                              sink: RecordingSink(), log: nil, onEvent: { events.add($0) },
                              reader: { try await LiveAPI.read($0, log: $1, session: session, onFirst: $2, onLine: $3) })
        brain.start()
        brain.submit("Open the report")
        _ = await waitUntil { events.kinds().contains(.failed) }
        return events.events.last
    }

    func testAFailedRequestIsNamedWithoutServerText() async {
        func body(_ code: String) -> String { #"{"error":{"code":"\#(code)","message":"\#(Self.secret)"}}"# }
        let streamed = #"data: {"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded","message":"\#(Self.secret)"}}}"# + "\n\n"
        let cases: [(StubAnswer, String)] = [
            (.http(401, body("invalid_api_key")), "(401)"), (.http(429, body("rate_limit_exceeded")), "rate limiting"),
            (.http(429, body("insufficient_quota")), "quota"), (.http(404, body("model_not_found")), "(404)"),
            (.http(503, Self.secret), "(503)"), (.http(200, streamed), "rate limiting"), (.http(200, ""), "ended early"),
            (.offline, "could not be reached"),
        ]
        for (answer, expected) in cases {
            let event = await fail(answer)
            XCTAssertEqual(event?.kind, .failed, expected)
            XCTAssertEqual(event?.reason, .modelFailed, expected)
            XCTAssertTrue(event?.note?.contains(expected) == true, "\(expected): \(event?.note ?? "nil")")
            XCTAssertFalse(event?.note?.contains("SECRET") == true)
        }
    }
}

enum StubAnswer { case http(Int, String), offline }

final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var answer = StubAnswer.offline
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        switch Self.answer {
        case .offline: client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .http(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
