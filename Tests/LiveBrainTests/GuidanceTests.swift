import XCTest
import Providers
import SkySteerCore
@testable import LiveBrain

@MainActor final class GuidanceTests: XCTestCase {
    private final class Capsule: LiveCapsule {
        var windowID: Int? { nil }
        func moveAside() { XCTFail("No input is expected") }
        var answers: [[ScreenMark]] = []
        var runs: [Int] = []
        func prepareGuidance(_ marks: [ScreenMark], run: Int, frame: LiveFrame, frames: LiveFrameSource) {
            answers.append(marks)
            runs.append(run)
        }
    }

    private let capsule = Capsule(), desktop = FakeDesktop(), sink = RecordingSink()
    private let events = Collector(), server = FakeServer()
    private let frames = FakeFrames(makeFrame(id: 1))

    private func start(_ reply: @escaping FakeServer.Reply) -> LiveBrain {
        let server = server, events = events
        desktop.capsule = capsule
        server.reply = reply
        var options = LiveOptions()
        options.liveMode = true
        let brain = LiveBrain(options: options, key: PlanAccess.reference, frames: frames, desktop: desktop,
                              sink: sink, log: nil, onEvent: { events.add($0) },
                              reader: { _, _, _, _ in XCTFail("Unexpected fallback") },
                              connect: { try server.connect() })
        brain.start()
        brain.submit("Show the choices")
        return brain
    }

    func testSubscriptionAnswerStreamsDrawingWithoutPostingInput() async throws {
        let display = CGRect(x: 0, y: 0, width: 400, height: 240)
        desktop.displayRect = display
        frames.latest = LiveFrame(id: 1, jpeg: Data(), geometry: LiveGeometry(display: display, longEdge: 200), capturedAt: nowMs())
        let brain = start { request, _ in
            request.begin()
            request.say("visi curious tilt\ndraw ri")
            request.say("ng 20 30 40 50 First option\ndraw arrow 80 40 112 85\n")
            request.say("draw line 10 30 70 30\ndraw highlight 70 80 90 90\ndraw path 10 10 20 12 25 40 10 10\nanswer Both are visible.\nkey return")
            request.endText()
            request.end()
        }
        defer { brain.shutdown() }
        _ = await waitUntil { self.events.kinds().contains(.answered) }
        let answer = try XCTUnwrap(events.events.last { $0.kind == .answered })
        XCTAssertEqual(capsule.runs, [answer.run])
        let marks = try XCTUnwrap(capsule.answers.first)
        XCTAssertEqual(marks.map(\.kind), [.ring, .arrow, .line, .highlight, .path])
        XCTAssertEqual(marks.last?.via, [CGPoint(x: 40, y: 24), CGPoint(x: 50, y: 80)])
        XCTAssertEqual(marks[0].label, "First option")
        XCTAssertEqual(marks[0].target, CGPoint(x: 60, y: 80))
        XCTAssertEqual(marks[1].target, CGPoint(x: 224, y: 170))
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertEqual(server.requests.count, 1)
        let prompt = try XCTUnwrap(server.requests.first?.body["instructions"] as? String)
        XCTAssertTrue(prompt.contains("draw <shape>"))
        XCTAssertTrue(prompt.contains("answer x y text"))
    }

    func testPointingOnlyAndNoTrailingConditionalClick() async {
        desktop.matches = [CGPoint(x: 20, y: 30)]
        let brain = start { request, _ in
            request.answer(request.number == 1 ? ["draw arrow 1 1 20 30", "click_label Open", "key return"] :
                ["answer 20 30 Here."])
        }
        defer { brain.shutdown() }
        _ = await waitUntil { self.events.kinds().contains(.answered) }
        let point = CGPoint(x: 20, y: 30)
        XCTAssertEqual(capsule.answers, [[ScreenMark(kind: .point, start: point, end: point)]])
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testIncompleteOrInvalidMarksCannotCarryOverOrPost() async {
        let brain = start { request, _ in
            switch request.number {
            case 1: request.answer(["draw ring 1 1 20 30", "click 10 10"])
            case 2: request.answer(["draw highlight 10 10 200 30", "answer Out of bounds"])
            default: request.answer(["answer No mark."])
            }
        }
        defer { brain.shutdown() }
        _ = await waitUntil { self.events.kinds().contains(.answered) }
        XCTAssertEqual(events.events.last?.note, "No mark.")
        XCTAssertTrue(capsule.answers.isEmpty)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testStopBeforeAnswerDiscardsDrawing() async throws {
        let brain = start { request, _ in
            request.begin()
            request.say("draw ring 10 10 60 30\n")
        }
        defer { brain.shutdown() }
        _ = await waitUntil { self.events.kinds().contains(.firstDelta) }
        let request = try XCTUnwrap(server.requests.first)
        brain.stopTask(.cancelled)
        request.say("answer Late.\n")
        request.endText()
        request.end()
        _ = await waitUntil { !brain.isTaskOpen }
        XCTAssertFalse(events.kinds().contains(.answered))
        XCTAssertTrue(capsule.answers.isEmpty)
        XCTAssertTrue(sink.actions.isEmpty)
    }

    func testFigurePartsReachAnswerWithoutAnyDesktopAction() async throws {
        let brain = start { request, _ in
            request.answer(request.number == 1
                ? ["figure sphere blue 0 0 0 2 2 2 Blue", "key return"]
                : ["figure cylinder teal 0 0 0 2 4 2 Body | cone orange 0 3 0 2 2 2 Upper tip", "answer Diagram"])
        }
        defer { brain.shutdown() }
        _ = await waitUntil { self.events.kinds().contains(.answered) }
        let parts = try XCTUnwrap(events.events.last { $0.kind == .answered }?.figure)
        XCTAssertEqual(parts.map(\.shape), [.cylinder, .cone])
        XCTAssertEqual(parts.last?.center, SIMD3(0, 3, 0))
        XCTAssertEqual(parts.last?.label, "Upper tip")
        XCTAssertTrue(sink.actions.isEmpty)
        XCTAssertTrue(capsule.answers.isEmpty)
    }

    func testFigureRejectsBadDimensionsUnknownGeometryAndExcessParts() {
        let part = "box red 1 1 1 1 1 1 A"
        for input in ["box red nan 0 0 1 1 1 A", "sphere red 1 1 1 0 1 1 A", "mesh red 1 1 1 1 1 1 A",
                      "box red 1 1 1 1 1 1", "box red 1 1 1 1 1 inf A", part + "|",
                      Array(repeating: part, count: 17).joined(separator: "|")] {
            XCTAssertThrowsError(try Step(line: "figure " + input))
        }
    }

    func testInvalidShapesAndUnboundedTextAreRejected() throws {
        for line in ["draw path 1 2 3 4 5", "draw path 1 2 3 4 nan 5", "draw arrow nan 1 2 3", "draw line 1 2 1 2", "draw ring 1 2 1 4", "draw circle 1 2 3 4",
                     "draw highlight 1 2 3", "draw arrow 1 2 3 4 " + String(repeating: "A", count: 49)] {
            XCTAssertThrowsError(try Step(line: line))
        }
        let step = try Step(line: "draw arrow 0 0 500 500 Next", coordinates: .thousandths,
                            imageSize: CGSize(width: 200, height: 120))
        XCTAssertEqual(step.command, .draw(.arrow, from: .zero, to: CGPoint(x: 100, y: 60), label: "Next"))
        XCTAssertFalse(step.command.sendsInput)
        XCTAssertFalse(LiveProfile.localCommands.contains("draw"))
    }
}
