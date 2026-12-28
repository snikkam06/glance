import Foundation
import Providers

/// The lasting connection to Gemini: one Antigravity ACP process for a whole session, with a conversation that is
/// already open and set to the user's model and thinking level before anyone asks for anything.
///
/// Each request starts in a fresh session, which takes about 10 ms and is made ahead of time. It carries the text of the
/// task and the screens it has left, so no context of another task can be in it. Going on in the same session would send
/// less, but Antigravity then took over 3 s to begin 16 of 117 replies, up to 11 s, and none of 96 in fresh sessions
/// (Helium, December 2026). `continues` keeps that way for comparison.
///
/// Only one prompt is ever under way in a session. The server takes a second one as steering: it ends the first at once
/// and lets the old reply run on under the new request, where a stale command could pass for an answer to the
/// correction. An abandoned prompt is therefore cancelled and its session retired; whatever still arrives for that
/// session has nowhere to go.
final class AntigravityLink: LiveTransport, @unchecked Sendable {
    typealias Object = Antigravity.Object

    struct Timeouts: Sendable {
        /// For the handshake and for opening a session. The first session of a process takes one to two seconds.
        var setup = 15_000.0
        /// Nothing says that a prompt was accepted, so a model that thinks for long looks like one that is gone.
        var firstOutput = 90_000.0, gap = 45_000.0
    }

    private enum Event: @unchecked Sendable {
        case thought, text(String, message: String?), ended(Object), failed(Error)
    }
    private struct Packet: @unchecked Sendable { let fields: Object }
    private struct Lost: Error {}
    private struct Silence: Error {}
    /// Nothing of a reply has come in, so the request may be sent once more.
    private struct Retry: Error { let reason: String, failure: ProviderError }
    private typealias Inbox = AsyncThrowingStream<Event, Error>.Continuation

    /// One process. Everything in it is guarded by the lock of its owner.
    private final class Link: @unchecked Sendable {
        enum State { case opening, open, closed }
        let number: Int, channel: any AgentChannel, madeAt = nowMs()
        var state = State.opening, usedAt = nowMs(), requests = 0, nextID = 0
        var calls: [Int: CheckedContinuation<Packet, Error>] = [:]
        /// Prompts under way, by request, with their session.
        var prompts: [Int: String] = [:]
        var inboxes: [String: Inbox] = [:]
        /// Open, configured and never prompted.
        var spare: String?, isPreparing = false
        /// The session the next request may go on in, and the messages it has already answered with.
        var current: String?, answered: Set<String> = []
        init(number: Int, channel: any AgentChannel) { (self.number, self.channel) = (number, channel) }
    }

    private let model: String, thinking: String?, continues: Bool
    private let connect: @Sendable () throws -> any AgentChannel
    private let timeouts: Timeouts, log: LiveRunLog?
    private let lock = NSLock()
    private var link: Link?, count = 0, closed = false
    /// Why the latest launch failed, and how many failed or were lost in a row without a whole reply in between.
    private var problem: ProviderError?, losses = 0
    private var numbers = TransportStats()
    /// A process that keeps dying is not restarted by itself. The next request still tries.
    private static let maxLosses = 3

    init(model: String, thinking: String?, continues: Bool = false, timeouts: Timeouts = Timeouts(), log: LiveRunLog? = nil,
         connect: @escaping @Sendable () throws -> any AgentChannel) {
        (self.model, self.thinking, self.continues) = (model, thinking, continues)
        (self.timeouts, self.log, self.connect) = (timeouts, log, connect)
    }

    deinit { link?.channel.close() }

    var name: String { "Antigravity" }
    var isReady: Bool { lock.withLock { link?.state == .open } }
    var stats: TransportStats { lock.withLock { numbers } }
    /// The documented steering would let commands of the old reply arrive as the answer to the correction.
    func steering() -> LiveSteering? { nil }

    // MARK: Process

    func open() {
        let new = lock.withLock { () -> Link? in
            guard !closed, link == nil else { return nil }
            count += 1
            numbers.launches += 1
            do { link = Link(number: count, channel: try connect()) } catch {
                problem = ProviderError.from(error)
                return nil
            }
            problem = nil
            return link
        }
        guard let new else { return }
        Task.detached(priority: .userInitiated) { [weak self] in await self?.prepare(new) }
    }

    func close() {
        let old = lock.withLock { () -> Link? in
            closed = true
            return link
        }
        if let old { lose(old, "session_ended") }
    }

    private func prepare(_ link: Link) async {
        do {
            try await link.channel.opened()
            let launched = nowMs()
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    while true {
                        let text = try await link.channel.receive()
                        guard let self else { return link.channel.close() }
                        self.route(text, link)
                    }
                } catch { self?.lose(link, "connection_lost") }
            }
            let hello = try await call(link, "initialize", ["protocolVersion": 1, "clientCapabilities": Object()])
            try Antigravity.checkHello(hello)
            let ready = nowMs()
            let session = try await makeSession(link)
            let ended = nowMs()
            let isOpen = lock.withLock { () -> Bool in
                (numbers.processMs, numbers.initializeMs, numbers.sessionMs) = (launched - link.madeAt, ready - launched, ended - ready)
                guard link.state == .opening else { return false }
                (link.state, link.spare) = (.open, session)
                return true
            }
            guard isOpen else { return }
            log?.write("socket_opened", ["connect_ms": ended - link.madeAt, "process_ms": launched - link.madeAt,
                                         "initialize_ms": ready - launched, "session_ms": ended - ready])
        } catch {
            lock.withLock { if self.link === link, link.state == .opening { problem = (error as? ProviderError) ?? Antigravity.failure } }
            lose(link, "handshake")
        }
    }

    /// `reason` is one of the fixed names in `TraceSchema`. Only the first one counts.
    private func lose(_ link: Link, _ reason: String) {
        let (calls, inboxes, ended, restart) = lock.withLock { () -> ([CheckedContinuation<Packet, Error>], [Inbox], [String: Any]?, Bool) in
            guard link.state != .closed else { return ([], [], nil, false) }
            let now = nowMs(), wasOpen = link.state == .open
            let ended: [String: Any] = ["reason": reason, "alive_ms": now - link.madeAt, "idle_ms": now - link.usedAt, "requests": link.requests]
            link.state = .closed
            if self.link === link { self.link = nil }
            losses += 1
            defer { (link.calls, link.prompts, link.inboxes, link.spare, link.current) = ([:], [:], [:], nil, nil) }
            // Come back before the next request needs it, unless it never worked.
            return (Array(link.calls.values), Array(link.inboxes.values), ended, !closed && wasOpen && losses <= Self.maxLosses)
        }
        guard let ended else { return }
        log?.write("socket_closed", ended)
        link.channel.close()
        calls.forEach { $0.resume(throwing: Lost()) }
        inboxes.forEach { $0.finish(throwing: Lost()) }
        if restart {
            lock.withLock { numbers.recoveries += 1 }
            open()
        }
    }

    private func ready() async throws -> Link {
        open()
        let deadline = nowMs() + timeouts.setup * 2
        while true {
            try Task.checkCancellation()
            let (link, state, isClosed, problem) = lock.withLock { (self.link, self.link?.state, closed, self.problem) }
            if isClosed { throw CancellationError() }
            guard let link, state != .closed else { throw problem ?? Antigravity.failure }
            if state == .open { return link }
            guard nowMs() < deadline else {
                lose(link, "handshake")
                throw ProviderError.timeout
            }
            try await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    // MARK: Messages

    private func encode(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes), as: UTF8.self)
    }

    private func post(_ link: Link, _ object: Object) {
        guard let text = try? encode(object) else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            do { try await link.channel.send(text) } catch { self?.lose(link, "connection_lost") }
        }
    }

    /// A short request about the connection itself. One that is not answered in time means that the process hangs.
    private func call(_ link: Link, _ method: String, _ params: Object) async throws -> Object {
        let limit = timeouts.setup
        let id = lock.withLock { () -> Int in link.nextID += 1; return link.nextID }
        let text = try encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        let watchdog = Task.detached { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000))
            self?.lose(link, "no_answer")
        }
        defer { watchdog.cancel() }
        let packet = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Packet, Error>) in
                let refusal = lock.withLock { () -> Error? in
                    if Task.isCancelled { return CancellationError() }
                    if link.state == .closed { return Lost() }
                    link.calls[id] = done
                    return nil
                }
                if let refusal { return done.resume(throwing: refusal) }
                Task.detached(priority: .userInitiated) { [weak self] in
                    do { try await link.channel.send(text) } catch { self?.lose(link, "connection_lost") }
                }
            }
        } onCancel: {
            let waiting = lock.withLock { link.calls.removeValue(forKey: id) }
            waiting?.resume(throwing: CancellationError())
        }
        if let error = packet.fields["error"] as? Object { throw refusal(error, link) }
        guard let result = packet.fields["result"] as? Object else { throw Antigravity.failure }
        return result
    }

    /// A process whose sign-in is gone never gets it back. The next one reads what the user has done since.
    private func refusal(_ error: Object, _ link: Link) -> ProviderError {
        // While it is being set up, `prepare` ends it and keeps the reason.
        if error["code"] as? Int == Antigravity.missingLogin, lock.withLock({ link.state == .open }) { lose(link, "handshake") }
        return Antigravity.problem(error)
    }

    private func route(_ text: String, _ link: Link) {
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object else { return lose(link, "connection_lost") }
        let params = fields["params"] as? Object, session = params?["sessionId"] as? String
        guard let method = fields["method"] as? String else {
            guard let id = fields["id"] as? Int else { return }
            let (call, inbox) = lock.withLock { () -> (CheckedContinuation<Packet, Error>?, Inbox?) in
                link.usedAt = nowMs()
                return (link.calls.removeValue(forKey: id), link.prompts.removeValue(forKey: id).flatMap { link.inboxes[$0] })
            }
            call?.resume(returning: Packet(fields: fields))
            // In line behind the text that came before it.
            inbox?.yield(.ended(fields))
            return
        }
        let inboxes = lock.withLock { () -> [Inbox] in
            link.usedAt = nowMs()
            return session.map { link.inboxes[$0].map { [$0] } ?? [] } ?? Array(link.inboxes.values)
        }
        if let id = fields["id"] {
            // A permission or anything else the agent asks for. It has no tools, so there is nothing to allow.
            post(link, ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unsupported"]])
            inboxes.forEach { $0.yield(.failed(Antigravity.failure)) }
            return
        }
        guard method == "session/update", session != nil, let inbox = inboxes.first, let update = params?["update"] as? Object else { return }
        switch update["sessionUpdate"] as? String {
        case "tool_call", "tool_call_update": inbox.yield(.failed(Antigravity.failure))
        case "agent_thought_chunk": inbox.yield(.thought)
        case "agent_message_chunk":
            guard let content = update["content"] as? Object, content["type"] as? String == "text",
                  let text = content["text"] as? String else { inbox.yield(.failed(Antigravity.failure)); return }
            inbox.yield(.text(text, message: update["messageId"] as? String))
        default: break
        }
    }

    // MARK: Sessions

    /// A new session is only handed out once the server has confirmed the chosen model and thinking level.
    private func makeSession(_ link: Link) async throws -> String {
        let created = try await call(link, "session/new", ["cwd": link.channel.folder, "mcpServers": [Object]()])
        guard let id = created["sessionId"] as? String, !id.isEmpty else { throw Antigravity.failure }
        var settings = try Antigravity.Settings(created)
        while let (key, value) = try settings.nextChange(model: model, thinking: thinking) {
            try settings.confirm(try await call(link, "session/set_config_option", ["sessionId": id, "configId": key, "value": value]), key, value)
        }
        guard settings.isSet(model: model, thinking: thinking) else { throw Antigravity.failure }
        return id
    }

    private func takeSession(_ link: Link) async throws -> String {
        if let spare = lock.withLock({ () -> String? in defer { link.spare = nil }; return link.spare }) { return spare }
        return try await makeSession(link)
    }

    /// Has the next session ready, so a correction or a new task does not wait for one.
    private func replenish(_ link: Link) {
        let isNeeded = lock.withLock { () -> Bool in
            guard link.state == .open, link.spare == nil, !link.isPreparing else { return false }
            link.isPreparing = true
            return true
        }
        guard isNeeded else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let session = try? await makeSession(link)
            lock.withLock {
                link.isPreparing = false
                if link.state == .open, link.spare == nil { link.spare = session }
            }
        }
    }

    /// Lets the server forget a conversation nothing will go on from.
    private func retire(_ session: String, _ link: Link, cancelling: Bool) {
        let id = lock.withLock { () -> Int? in
            guard link.state == .open else { return nil }
            if link.current == session { (link.current, link.answered) = (nil, []) }
            link.nextID += 1
            return link.nextID
        }
        guard let id else { return }
        // One after the other on the same task: the close must not overtake the cancel.
        let messages = (cancelling ? [["jsonrpc": "2.0", "method": "session/cancel", "params": ["sessionId": session]] as Object] : [])
            + [["jsonrpc": "2.0", "id": id, "method": "session/close", "params": ["sessionId": session]]]
        let texts = messages.compactMap { try? encode($0) }
        Task.detached(priority: .userInitiated) { [weak self] in
            do { for text in texts { try await link.channel.send(text) } } catch { self?.lose(link, "connection_lost") }
        }
    }

    // MARK: Requests

    func respond(_ request: LiveRequest, steering: LiveSteering? = nil, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        var chain = request.chain, isRetry = false
        while true {
            try Task.checkCancellation()
            let began = nowMs()
            do {
                let link = try await ready()
                if let known = chain {
                    let isLive = lock.withLock { link.number == known.link && link.current == known.responseID }
                    if !isLive || known.pictures + request.pictures(chained: true) > LiveSocket.maxPictures { chain = nil }
                }
                let session: String
                if let known = chain { session = known.responseID } else {
                    session = try await takeSession(link)
                    // Nothing goes on from the conversation before this one.
                    let old = lock.withLock { () -> String? in
                        defer { (link.current, link.answered) = (session, []) }
                        return link.current
                    }
                    if let old { retire(old, link, cancelling: false) }
                }
                return try await exchange(request, chain, session, link, connectMs: nowMs() - began, log: log, onFirst: onFirst, onLine: onLine)
            } catch let retry as Retry {
                if Task.isCancelled { throw CancellationError() }
                guard !isRetry else { throw retry.failure }
                log?.write("request_retried", ["reason": retry.reason])
            } catch is Lost {
                // The process ended while a session was being opened.
                try Task.checkCancellation()
                if lock.withLock({ closed }) { throw CancellationError() }
                guard !isRetry else { throw ProviderError.streamEnded }
                log?.write("request_retried", ["reason": "connection_lost"])
            }
            (chain, isRetry) = (nil, true)
        }
    }

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var last = nowMs(), any = false
        func touch() { lock.withLock { (last, any) = (nowMs(), true) } }
        var state: (last: Double, any: Bool) { lock.withLock { (last, any) } }
    }

    private func exchange(_ request: LiveRequest, _ chain: LiveSocket.Chain?, _ session: String, _ link: Link, connectMs: Double,
                          log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        let encoding = nowMs()
        let id = lock.withLock { () -> Int in link.nextID += 1; return link.nextID }
        let message = try encode(["jsonrpc": "2.0", "id": id, "method": "session/prompt",
                                  "params": ["sessionId": session, "prompt": request.blocks(chain: chain)] as Object])
        let sent = nowMs()
        let (events, inbox) = AsyncThrowingStream<Event, Error>.makeStream()
        var isReused = false
        let isOpen = lock.withLock { () -> Bool in
            guard link.state == .open, !Task.isCancelled else { return false }
            isReused = link.requests > 0
            (link.inboxes[session], link.prompts[id]) = (inbox, session)
            (link.requests, link.usedAt) = (link.requests + 1, sent)
            numbers.requests += 1
            if isReused { numbers.reused += 1 }
            if chain != nil { numbers.continued += 1 }
            numbers.encodeMs = sent - encoding
            return true
        }
        guard isOpen else {
            retire(session, link, cancelling: false)
            try Task.checkCancellation()
            throw Retry(reason: "connection_lost", failure: .streamEnded)
        }
        var isComplete = false
        defer {
            lock.withLock { (link.inboxes[session], link.prompts[id]) = (nil, nil) }
            // Also after a failure: nobody knows what the server made of the turn.
            if !isComplete { retire(session, link, cancelling: true) }
            replenish(link)
        }
        log?.write("request_sent", ["transport": "acp", "host": "antigravity", "reused": isReused, "chained": chain != nil,
                                    "connect_ms": connectMs, "encode_ms": sent - encoding, "body_bytes": message.utf8.count,
                                    "earlier_screens": chain == nil ? request.earlier.count : 0])
        // Sending cannot be cancelled, so it must not hold up a correction.
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await link.channel.send(message)
                let took = nowMs() - sent
                self?.lock.withLock { self?.numbers.dispatchMs = took }
                log?.write("request_uploaded", ["dispatch_ms": took])
            } catch { self?.lose(link, "connection_lost") }
        }
        // While the model works, not after: the spare must be there when a correction comes.
        replenish(link)
        let clock = Clock(), timeouts = timeouts
        let watchdog = Task.detached {
            while !Task.isCancelled {
                let (last, any) = clock.state, left = last + (any ? timeouts.gap : timeouts.firstOutput) - nowMs()
                guard left > 0 else { return inbox.finish(throwing: Silence()) }
                try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000))
            }
        }
        defer { watchdog.cancel() }

        var reply = AgentReply(), hasThought = false
        do {
            for try await event in events {
                clock.touch()
                try Task.checkCancellation()
                switch event {
                case .thought:
                    if !hasThought { log?.write("first_thought") }
                    hasThought = true
                case .failed(let error): throw error
                case .text(let text, let message):
                    // Text of a turn that is over must never pass for this one's.
                    if let message, lock.withLock({ link.answered.contains(message) }) { throw Antigravity.failure }
                    if !reply.hasOutput {
                        log?.write("first_output")
                        onFirst()
                    }
                    try reply.take(text, message: message, onLine: onLine)
                case .ended(let fields):
                    if let error = fields["error"] as? Object {
                        if error["code"] as? Int == Antigravity.missingSession, !reply.hasOutput {
                            throw Retry(reason: "chain_missing", failure: Antigravity.failure)
                        }
                        throw refusal(error, link)
                    }
                    guard let result = fields["result"] as? Object else { throw Antigravity.failure }
                    try reply.finish(result["stopReason"] as? String, onLine: onLine)
                    isComplete = true
                    finished(result["usage"] as? Object, took: nowMs() - sent, log: log)
                    let pictures = (chain?.pictures ?? 0) + request.pictures(chained: chain != nil)
                    let goesOn = lock.withLock { () -> Bool in
                        losses = 0
                        link.answered.formUnion(reply.messages)
                        return link.state == .open && link.current == session
                    }
                    guard continues, goesOn, pictures < LiveSocket.maxPictures else { return nil }
                    return LiveSocket.Chain(responseID: session, lane: "acp", link: link.number, pictures: pictures, lines: reply.lines)
                }
            }
        } catch is Lost {
            try Task.checkCancellation()
            if lock.withLock({ closed }) { throw CancellationError() }
            throw reply.hasOutput ? ProviderError.streamEnded : Retry(reason: "connection_lost", failure: .streamEnded)
        } catch is Silence {
            lose(link, "no_answer")
            throw ProviderError.timeout
        }
        try Task.checkCancellation()
        throw ProviderError.streamEnded
    }

    private func finished(_ usage: Object?, took: Double, log: LiveRunLog?) {
        var fields: [String: Any] = [:]
        fields["input_tokens"] = usage?["inputTokens"]
        fields["cached_tokens"] = usage?["cachedReadTokens"]
        fields["output_tokens"] = usage?["outputTokens"]
        fields["thought_tokens"] = usage?["thoughtTokens"]
        if let tokens = usage?["outputTokens"] as? Int, tokens > 0, took > 0 {
            let speed = Double(tokens) / took * 1000
            fields["tokens_per_s"] = (speed * 10).rounded() / 10
            lock.withLock { (numbers.outputTokens, numbers.tokensPerSecond) = (tokens, speed) }
        }
        lock.withLock {
            (numbers.inputTokens, numbers.cachedTokens, numbers.thoughtTokens)
                = (fields["input_tokens"] as? Int, fields["cached_tokens"] as? Int, fields["thought_tokens"] as? Int)
        }
        log?.write("response_done", fields)
    }
}

/// Turns the text of one agent turn into complete lines. A line runs as soon as its newline is here; the last one,
/// which has none, only once the server says that the turn ended normally.
struct AgentReply {
    private static let maxBytes = 65_536
    let service: String, failure: ProviderError
    private var assembler = LiveLineAssembler(), bytes = 0, message: String?
    private(set) var hasOutput = false, lines = 0, messages: Set<String> = []

    init(service: String = "Gemini", failure: ProviderError = Antigravity.failure) { (self.service, self.failure) = (service, failure) }

    mutating func take(_ text: String, message next: String?, onLine: (String) -> Void) throws {
        if hasOutput, next != message {
            // The rest of a line never comes from another message: half a command must not be completed by accident.
            guard assembler.flush().isEmpty else { throw failure }
        }
        message = next
        if let next { messages.insert(next) }
        hasOutput = true
        bytes += text.utf8.count
        guard bytes <= Self.maxBytes else { throw ProviderError.invalidResponse("The reply was too long.") }
        hand(assembler.push(text), onLine)
    }

    mutating func finish(_ reason: String?, onLine: (String) -> Void) throws {
        switch reason {
        case "end_turn": hand(assembler.flush(), onLine)
        case "refusal": throw ProviderError.refused("\(service) declined this request.")
        case "max_tokens", "max_turn_requests": throw ProviderError.invalidResponse("The reply was cut off.")
        case "cancelled": throw ProviderError.streamEnded
        default: throw failure
        }
    }

    private mutating func hand(_ complete: [String], _ onLine: (String) -> Void) {
        lines += complete.count
        complete.forEach(onLine)
    }
}

extension LiveRequest {
    /// The content of one ACP prompt: what is new since `chain`, or the whole context. The instructions are the agent's
    /// own system prompt, set when its process started.
    func blocks(chain: LiveSocket.Chain?) -> [[String: Any]] {
        let body = LiveAPI.body(options: options, history: chain.map { Array(history[$0.from...]) } ?? history, words: nil, frame: frame,
                                focus: focus, detail: detail, notes: chain == nil ? notes : nil, earlier: chain == nil ? earlier : [],
                                unchanged: chain != nil && reuseWaitFrame)
        var blocks: [[String: Any]] = []
        func add(_ text: String) { if !text.isEmpty { blocks.append(["type": "text", "text": text + "\n"]) } }
        for item in body["input"] as? [[String: Any]] ?? [] {
            // A chained prompt goes to a conversation that already holds the model's own replies.
            let isOwn = item["role"] as? String == "assistant"
            if isOwn, chain != nil { continue }
            let lead = isOwn ? "You replied earlier:\n" : ""
            if let text = item["content"] as? String { add(lead + text) }
            for part in item["content"] as? [[String: Any]] ?? [] {
                if let text = part["text"] as? String { add(lead + text) }
                if let url = part["image_url"] as? String, let comma = url.firstIndex(of: ",") {
                    blocks.append(["type": "image", "mimeType": "image/jpeg", "data": String(url[url.index(after: comma)...])])
                }
            }
        }
        return blocks
    }
}
