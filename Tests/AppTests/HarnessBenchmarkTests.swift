import CoreGraphics
import LiveBrain
import Providers
import XCTest
import SkySteerCore
@testable import SkySteerApp

/// Whole tasks against a made-up screen that changes on a clock and a made-up model that answers only what its picture
/// shows. Counts requests, time and input that landed in the wrong place. Set SKYSTEER_BENCH to the number of rounds for
/// medians and every moment; the delays are simulated, so the times compare versions of SkySteer and say nothing about a real model.
@MainActor final class HarnessBenchmarkTests: XCTestCase {
    nonisolated static let firstLineMs = 600.0, lineMs = 30.0, startMs = 450.0, turnEndMs = 700.0, finalMs = 350.0

    private struct Outcome { var requests = 0, cancelled = 0, wrong = 0, inputs = 0, finished = false, first: Double?, total = 0.0 }

    private var options: LiveOptions {
        var value = LiveOptions()
        value.liveMode = ProcessInfo.processInfo.environment["OVC_BENCH_LIVE"] == "1"
        value.adaptiveReasoning = ProcessInfo.processInfo.environment["OVC_BENCH_ADAPTIVE"] == "1"
        return value
    }

    private let rounds = Int(ProcessInfo.processInfo.environment["SKYSTEER_BENCH"] ?? "") ?? 1

    private func report(_ name: String, _ results: [Outcome]) {
        func median(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return sorted.isEmpty ? "-" : String(Int(sorted[sorted.count / 2]))
        }
        func list(_ value: (Outcome) -> Int) -> String { results.map { String(value($0)) }.joined(separator: ",") }
        print("BENCH | \(name) | requests \(list(\.requests)) | in vain \(list(\.cancelled)) | finished \(results.filter(\.finished).count)/\(results.count)"
              + " | wrong \(results.map(\.wrong).reduce(0, +)) | first \(median(results.compactMap(\.first))) ms | total \(median(results.map(\.total))) ms")
    }

    // MARK: Typed tasks

    private func typed(_ scene: World.Scene) async -> Outcome {
        let world = World(scene), events = EventList(), model = PictureModel(world)
        let brain = LiveBrain(options: options, key: "k", frames: world, desktop: WorldDesktop(world), sink: world, log: nil,
                              onEvent: { events.add($0) }, reader: { try await model.reply($0, first: $2, line: $3) })
        brain.start()
        let started = nowMs()
        brain.submit("Do it")
        let result = await finish(brain, world, model, events, from: started)
        brain.shutdown()
        return result
    }

    private func finish(_ brain: LiveBrain, _ world: World, _ model: PictureModel, _ events: EventList, from started: Double) async -> Outcome {
        let deadline = nowMs() + 15_000
        func ended() -> Bool { events.kinds.contains { [.finished, .finishedWithoutAction, .finishedUnverified, .failed, .stopped].contains($0) } && !brain.isTaskOpen }
        while !ended(), nowMs() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        return Outcome(requests: model.count, cancelled: model.cancelled, wrong: world.wrong, inputs: world.inputs.count,
                      finished: events.kinds.contains(.finished), first: world.inputs.first.map { $0 - started }, total: nowMs() - started)
    }

    private func run(_ name: String, _ scenes: [World.Scene], rounds: Int? = nil) async -> [Outcome] {
        var results: [Outcome] = []
        for _ in 0..<(rounds ?? self.rounds) { for scene in scenes { results.append(await typed(scene)) } }
        report(name, results)
        return results
    }

    func testAnUnchangedScreen() async {
        let results = await run("form, still screen", [.init(task: .form)])
        // This field has no readable AX value. One look after typing,
        // then a separate look after submitting the form.
        XCTAssertTrue(results.allSatisfy { $0.finished && $0.wrong == 0 && $0.requests == 3 && $0.inputs == 3 })
    }

    func testAPageThatKeepsRedrawing() async {
        for (name, every) in [("two clicks, page redraws every 200 ms", 200.0), ("two clicks, page redraws every 700 ms", 700.0)] {
            let results = await run(name, [.init(task: .twoPages, redrawEvery: every)])
            XCTAssertTrue(results.allSatisfy { $0.finished && $0.wrong == 0 && $0.inputs == 2 }, name)
            XCTAssertTrue(results.allSatisfy { $0.requests == 3 && $0.cancelled == 0 }, "one request for each look: \(name)")
        }
        let keys = await run("type and Return, page redraws every 200 ms", [.init(task: .typeAndReturn, redrawEvery: 200)])
        XCTAssertTrue(keys.allSatisfy { $0.finished && $0.wrong == 0 && $0.requests == 3 && $0.inputs == 2 && $0.cancelled == 0 })
    }

    /// Something comes between the picture and the commands planned on it.
    func testADialogThatComesWhileTheModelThinks() async {
        let times = rounds > 1 ? [100.0, 300, 500, 570, 590] : [590]
        let all = [(World.Work.form, "form"), (.returnOnly, "Return"), (.twoPages, "two clicks"), (.typeAndReturn, "type and Return")]
        for (task, tasks) in all.prefix(rounds > 1 ? 4 : 2) {
            for takesFocus in [true, false] {
                let name = "\(tasks), dialog \(takesFocus ? "takes the keyboard" : "only covers")"
                // Every moment once: 40 tasks take long enough.
                let results = await run(name, times.map { .init(task: task, dialogAt: $0, dialogTakesFocus: takesFocus) }, rounds: 1)
                XCTAssertEqual(results.map(\.wrong).reduce(0, +), 0, name)
                XCTAssertTrue(results.allSatisfy { $0.finished && $0.requests <= 5 && $0.cancelled == 0 }, name)
            }
        }
    }

    /// The keys were planned together, and the first one, or a click before it, has already gone out.
    func testADialogBetweenTwoCommandsOfOneReply() async {
        for (task, name) in [(World.Work.typeAndReturn, "type, dialog, Return"), (.form, "click, type, dialog, Return")] {
            for takesFocus in [true, false] {
                for again in rounds > 1 || !takesFocus ? [nil, 500.0] : [nil] {
                    let name = name + (takesFocus ? ", takes the keyboard" : ", only covers") + (again == nil ? "" : ", and another one")
                    let results = await run(name, [.init(task: task, dialogTakesFocus: takesFocus, dialogAfterText: true, secondAfter: again)])
                    XCTAssertTrue(results.allSatisfy { $0.wrong == 0 && $0.finished && $0.requests <= 7 }, name)
                }
            }
        }
    }

    func testAScreenThatNeverRestsEndsWithoutABlindKey() async {
        let results = await run("Return, full-screen video", [.init(task: .returnOnly, redrawEvery: World.video)])
        XCTAssertTrue(results.allSatisfy { !$0.finished && $0.inputs == 0 && $0.requests == 3 })
    }

    // MARK: Spoken tasks

    private enum Say { case words(String, ms: Double), quiet(ms: Double) }

    private func spoken(_ script: [Say], lost: Bool = false, duringTask: Bool = false) async throws -> Outcome {
        let world = World(.init(task: .spoken)), events = EventList(), model = PictureModel(world), audio = Audio()
        let brain = LiveBrain(options: options, key: "k", frames: world, desktop: WorldDesktop(world), sink: world, log: nil,
                              onEvent: { events.add($0) }, reader: { try await model.reply($0, first: $2, line: $3) })
        brain.start()
        let bridge = LiveBridge(gate: brain.gate) { work in DispatchQueue.main.async { MainActor.assumeIsolated { work(brain) } } }
        let service = Transcriber(lost: lost)
        let voice = VoiceInput(target: bridge, audio: audio, connect: { service }, onStatus: { _ in })
        try await voice.start(continuous: true)
        try await Task.sleep(nanoseconds: 60_000_000)
        if duringTask {
            brain.submit("Open the report")
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        // In real time, 50 ms at a time.
        var next = nowMs(), spokenUntil = next
        func feed(_ ms: Double, loud: Bool) async throws {
            for _ in 0..<Int(ms / 50) {
                audio.feed(loud: loud)
                next += 50
                try await Task.sleep(nanoseconds: UInt64(max(0, next - nowMs()) * 1_000_000))
            }
        }
        for part in script {
            switch part {
            case .words(let text, let ms):
                if text.contains("folder") { world.expect(folder: true) }
                service.hear(text, afterMs: min(ms, Self.startMs))
                try await feed(ms, loud: true)
                spokenUntil = nowMs()
            case .quiet(let ms): try await feed(ms, loud: false)
            }
        }
        // The service hears by itself that the sentence is over, some time into the quiet after it.
        try await feed(Self.turnEndMs, loud: false)
        service.end()
        let result = lost ? try await nothing(brain, world, model, spokenUntil) : await finish(brain, world, model, events, from: spokenUntil)
        await voice.abort()
        brain.shutdown()
        return result
    }

    private func nothing(_ brain: LiveBrain, _ world: World, _ model: PictureModel, _ started: Double) async throws -> Outcome {
        try await Task.sleep(nanoseconds: 1_200_000_000)
        return Outcome(requests: model.count, cancelled: model.cancelled, wrong: world.inputs.count, inputs: world.inputs.count, finished: false,
                      first: nil, total: nowMs() - started)
    }

    private func speech(_ name: String, _ script: [Say], lost: Bool = false, duringTask: Bool = false) async throws -> [Outcome] {
        var results: [Outcome] = []
        for _ in 0..<rounds { results.append(try await spoken(script, lost: lost, duringTask: duringTask)) }
        report(name, results)
        return results
    }

    func testSpokenTasks() async throws {
        let plain = try await speech("spoken in one go", [.words("Open the report", ms: 900)])
        XCTAssertTrue(plain.allSatisfy { $0.finished && $0.wrong == 0 && $0.requests == 2 && $0.cancelled == 0 })
        let revised = try await speech("spoken with a short stop, then changed", [.words("Open the report", ms: 900), .quiet(ms: 250), .words(" folder", ms: 600)])
        XCTAssertTrue(revised.allSatisfy { $0.finished && $0.wrong == 0 && $0.requests == 2 && $0.cancelled == 0 }, "nothing is planned on half a sentence")
        let lost = try await speech("the end of the sentence is lost", [.words("Open the report", ms: 900)], lost: true)
        XCTAssertTrue(lost.allSatisfy { $0.inputs == 0 && $0.requests == 0 })
        let interjection = try await speech("correction while the model thinks", [.words("No, the folder", ms: 700)], duringTask: true)
        // The service hears that speech has started some 0.45 s after it does, and the model's first line comes 0.2 s
        // after the correction begins: that one action still lands. Nothing after it does.
        XCTAssertTrue(interjection.allSatisfy { $0.finished && $0.wrong == 1 && $0.inputs == 2 && $0.cancelled == 1 })
    }
}

// MARK: The made-up Mac

private final class World: LiveFrameSource, InputSink, @unchecked Sendable {
    enum Work { case form, twoPages, typeAndReturn, returnOnly, spoken }
    /// Nearly the whole picture differs every time, as in a full-screen video.
    static let video = 60.0
    struct Scene { var task: Work, redrawEvery: Double? = nil, dialogAt: Double? = nil, dialogTakesFocus = true,
        /// The dialog comes as soon as text has arrived, whatever the clock says.
        dialogAfterText = false, secondAfter: Double? = nil }
    struct State { var step = 0, dialog = false, focused = false }

    static let size = CGSize(width: 200, height: 120), dismiss = CGPoint(x: 100, y: 100)
    let scene: Scene
    let page = ElementRef(pid: 42, role: "AXWebArea", object: NSObject()), field = ElementRef(pid: 42, role: "AXTextField", object: NSObject())
    let dialogButton = ElementRef(pid: 42, role: "AXButton", object: NSObject())
    private let lock = NSLock()
    private var step = 0, hasFocus: Bool, hasText = false, dismissedAt: [Double] = [], begun: Double?, sent: [Double] = [], errors = 0
    private var lastKey = "", nextID = 0, changedAt = nowMs(), wantsFolder = false

    init(_ scene: Scene) { (self.scene, hasFocus) = (scene, [.typeAndReturn, .returnOnly].contains(scene.task)) }

    var inputs: [Double] { lock.withLock { sent } }
    var wrong: Int { lock.withLock { errors } }
    /// The clock of the scene starts with the first request.
    func begin() { lock.withLock { begun = begun ?? nowMs() } }
    func expect(folder: Bool) { lock.withLock { wantsFolder = wantsFolder || folder } }

    private var dialogIsUp: Bool {
        guard let begun else { return false }
        guard let last = dismissedAt.last else { return scene.dialogAfterText ? hasText : scene.dialogAt.map { nowMs() - begun >= $0 } == true }
        return dismissedAt.count == 1 && scene.secondAfter.map { nowMs() - last >= $0 } == true
    }
    var state: State { lock.withLock { State(step: step, dialog: dialogIsUp, focused: hasFocus) } }
    var focus: ElementRef { lock.withLock { dialogIsUp && scene.dialogTakesFocus ? dialogButton : hasFocus ? field : page } }

    func perform(_ action: InputAction) throws {
        lock.withLock {
            sent.append(nowMs())
            if dialogIsUp {
                if case .click(let point, _) = action, point == Self.dismiss { dismissedAt.append(nowMs()) } else { errors += 1 }
                return
            }
            if case .text = action { hasText = true }
            switch (scene.task, step, action) {
            case (.form, 0, .click(CGPoint(x: 60, y: 30), _)): (step, hasFocus) = (1, true)
            case (.form, 1, .text), (.typeAndReturn, 0, .text): step += 1
            case (.form, 2, .key), (.typeAndReturn, 1, .key), (.returnOnly, 0, .key): step += 1
            case (.twoPages, 0, .click(CGPoint(x: 60, y: 80), _)), (.twoPages, 1, .click(CGPoint(x: 140, y: 80), _)): step += 1
            case (.spoken, 0, .click(let point, _)) where point == CGPoint(x: wantsFolder ? 140 : 60, y: 80): step += 1
            default: errors += 1
            }
        }
    }

    var checkedAt: Double { nowMs() }
    var latest: LiveFrame? {
        lock.withLock {
            let redraw = scene.redrawEvery.map { Int(nowMs() / $0) % 5 } ?? 0, dialog = dialogIsUp
            let key = "step=\(step) dialog=\(dialog) redraw=\(redraw)"
            if key != lastKey { (lastKey, nextID, changedAt) = (key, nextID + 1, nowMs()) }
            let width = Int(Self.size.width), height = Int(Self.size.height)
            var signature = [UInt8](repeating: 100, count: 2560), pixels = [UInt8](repeating: 100, count: width * height * 4)
            // A banner over the top tenth, away from every target. The step changes one line.
            for cell in 0..<256 { signature[cell] = UInt8(100 + redraw * 30) }
            if scene.redrawEvery == Self.video { for cell in 330..<2560 { signature[cell] = UInt8(truncatingIfNeeded: (Int(nowMs() / Self.video) % 9973 + 7) * (cell + 11)) } }
            for cell in 320..<330 { signature[cell] = UInt8(100 + step * 40) }
            if dialog {
                for row in 8..<38 { for column in 12..<52 { signature[row * 64 + column] = 250 } }
                for y in 22..<115 { for x in 38..<163 { for part in 0..<3 { pixels[(y * width + x) * 4 + part] = 250 } } }
            }
            return LiveFrame(id: nextID, jpeg: Data(key.utf8), geometry: LiveGeometry(display: CGRect(origin: .zero, size: Self.size), pixels: Self.size),
                             capturedAt: changedAt, signature: signature, pixels: pixels, width: width, height: height)
        }
    }
}

@MainActor private final class WorldDesktop: LiveDesktop {
    let world: World
    init(_ world: World) { self.world = world }
    func target(at point: CGPoint) -> LiveTarget {
        let element = world.state.dialog ? world.dialogButton : point.y < 50 ? world.field : world.page
        return LiveTarget(isPassword: false, pid: 42, element: element)
    }
    func focus() -> LiveTarget { LiveTarget(isPassword: false, pid: 42, element: world.focus) }
    func focusedElement() -> ElementRef? { world.focus }
    func display() -> CGRect { CGRect(origin: .zero, size: World.size) }
    func frontApp() -> (pid: Int32, bundleID: String?)? { (42, "com.example.browser") }
    func bundleID(pid: Int32) -> String? { "com.example.browser" }
    func windows() -> [WindowStamp] { [WindowStamp(id: 1, pid: 42, bounds: display(), isOwn: false)] }
    var secureInput: Bool { false }
    var ownsKeyboard: Bool { false }
    func text(of field: ElementRef) -> String? { nil }
    func apps() -> [String] { [] }
    func openApp(_ name: String, commit: (() -> Void) throws -> Void) async throws {}
}

// MARK: The made-up services

/// Answers from the picture and the words in the request alone, like a model that makes no mistakes.
private final class PictureModel: @unchecked Sendable {
    private let world: World, lock = NSLock()
    private var started = 0, cut = 0
    init(_ world: World) { self.world = world }
    var count: Int { lock.withLock { started } }
    var cancelled: Int { lock.withLock { cut } }

    func reply(_ request: URLRequest, first: () -> Void, line: (String) -> Void) async throws {
        lock.withLock { started += 1 }
        world.begin()
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let input = body?["input"] as? [[String: Any]] ?? []
        let words = input.compactMap { $0["content"] as? String }.joined(separator: "\n")
        let url = (input.last?["content"] as? [[String: Any]])?.compactMap { $0["image_url"] as? String }.first ?? ""
        let picture = String(decoding: Data(base64Encoded: String(url.split(separator: ",").last ?? "")) ?? Data(), as: UTF8.self)
        var isUsed = false
        do {
            try await Task.sleep(nanoseconds: UInt64(HarnessBenchmarkTests.firstLineMs * 1_000_000))
            first()
            for text in answer(picture, words) {
                try await Task.sleep(nanoseconds: UInt64(HarnessBenchmarkTests.lineMs * 1_000_000))
                line(text)
                isUsed = true
            }
        } catch {
            // Only a reply of which nothing was used was asked for in vain.
            if !isUsed { lock.withLock { cut += 1 } }
            throw error
        }
    }

    private func answer(_ picture: String, _ words: String) -> [String] {
        if picture.contains("dialog=true") { return ["click \(Int(World.dismiss.x)) \(Int(World.dismiss.y))"] }
        let step = Int(picture.dropFirst(5).prefix(1)) ?? 0
        switch world.scene.task {
        case .form: return Array(["click 60 30", "type hello", "key return", "done"].dropFirst(step))
        case .typeAndReturn: return Array(["type hello", "key return", "done"].dropFirst(step))
        case .returnOnly: return Array(["key return", "done"].dropFirst(step))
        case .twoPages: return [["click 60 80"], ["click 140 80"], ["done"]][min(step, 2)]
        case .spoken: return step == 0 ? [words.contains("folder") ? "click 140 80" : "click 60 80"] : ["done"]
        }
    }
}

private final class Audio: AudioSource, @unchecked Sendable {
    private let stream: AsyncStream<Data>, input: AsyncStream<Data>.Continuation
    init() { (stream, input) = AsyncStream<Data>.makeStream() }
    func start() throws -> AsyncStream<Data> { stream }
    func stop() { input.finish() }
    func feed(loud: Bool) {
        let samples = (0..<1200).map { Int16(loud ? 8000 * sin(Double($0) / 17) : 0) }
        input.yield(samples.withUnsafeBufferPointer { Data(buffer: $0) })
    }
}

/// Hears that speech has started soon after it does, and the end of the sentence when told. The words come only once the
/// sentence is over, as from the service. One sentence only.
private final class Transcriber: TranscriptionSocket, @unchecked Sendable {
    private let stream: AsyncThrowingStream<String, Error>, input: AsyncThrowingStream<String, Error>.Continuation
    private let lock = NSLock(), lost: Bool
    private var text = ""
    init(lost: Bool) {
        self.lost = lost
        (stream, input) = AsyncThrowingStream<String, Error>.makeStream()
        input.yield(#"{"type":"session.updated"}"#)
    }
    private func later(_ ms: Double, _ message: String) {
        let input = input
        DispatchQueue.global().asyncAfter(deadline: .now() + ms / 1000) { input.yield(message) }
    }
    func hear(_ words: String, afterMs ms: Double) {
        let first = lock.withLock { () -> Bool in
            defer { text += words }
            return text.isEmpty
        }
        if first { later(ms, #"{"type":"input_audio_buffer.speech_started","item_id":"a"}"#) }
    }
    func end() {
        later(0, #"{"type":"input_audio_buffer.speech_stopped","item_id":"a"}"#)
        later(10, #"{"type":"input_audio_buffer.committed","item_id":"a"}"#)
        let words = lock.withLock { lost ? "" : text }
        later(HarnessBenchmarkTests.finalMs, #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"a","transcript":"\#(words)"}"#)
    }
    func send(_ message: String) async throws {}
    func receive() async throws -> String {
        for try await message in stream { return message }
        throw URLError(.cancelled)
    }
    func close() { input.finish() }
}
