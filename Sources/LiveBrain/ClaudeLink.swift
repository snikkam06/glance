import Foundation
import Providers

/// The connection to Claude through the user's own Claude Code CLI, signed in with their plan.
///
/// One process is one conversation. A task goes on in its process, so a request adds only what is new. Whatever starts
/// over (a new task, a correction, too many pictures) takes the spare process, which is already up and has never been
/// given anything, while the old one is ended. An interrupted reply therefore has no way to reach a later request, and
/// nothing of one task can be in the context of another.
///
/// Each process says who is signed in before it gets its first message. Without a Claude plan it never gets one.
final class ClaudeLink: LiveTransport, @unchecked Sendable {
    typealias Object = ClaudeCode.Object

    struct Timeouts: Sendable {
        var setup = 15_000.0
        /// Nothing says that a message was accepted, so a model that thinks for long looks like one that is gone.
        var firstOutput = 90_000.0, gap = 45_000.0
    }

    private enum Event: @unchecked Sendable {
        case began(String), thought, text(String), stopping(String?), ended(Object), failed(ProviderError)
    }
    private struct Packet: @unchecked Sendable { let fields: Object }
    private struct Lost: Error {}
    private struct Silence: Error {}
    /// Nothing of a reply has come in, so the request may be sent once more.
    private struct Retry: Error { let reason: String, failure: ProviderError }
    private typealias Inbox = AsyncThrowingStream<Event, Error>.Continuation

    /// One process and its conversation. Everything in it is guarded by the lock of its owner.
    private final class Link: @unchecked Sendable {
        enum State { case opening, open, closed }
        let number: Int, channel: any AgentChannel, madeAt = nowMs()
        var state = State.opening, usedAt = nowMs(), requests = 0
        var hello: CheckedContinuation<Packet, Error>?, catalog: ClaudeCatalog?
        var inbox: Inbox?, isOverLimit = false
        init(number: Int, channel: any AgentChannel) { (self.number, self.channel) = (number, channel) }
    }

    private let continues: Bool, keepsSpare: Bool
    private let connect: @Sendable () throws -> any AgentChannel
    private let timeouts: Timeouts, log: LiveRunLog?
    private let lock = NSLock()
    /// Up or on its way, and never given anything.
    private var spare: Link?
    /// Holds the conversation the next request may go on in.
    private var current: Link?
    private var count = 0, closed = false
    /// Why the latest launch failed, and how many were lost in a row without a whole reply in between.
    private var problem: ProviderError?, losses = 0
    private var numbers = TransportStats()
    /// A process that keeps dying is not restarted by itself. The next request still tries.
    private static let maxLosses = 3
    /// The CLI tries again by itself, for minutes if it has to. The user is waiting, so it gets a few seconds.
    private static let maxServerRetries = 3

    /// Without `continues` every request gets a process of its own, which ends with the reply.
    init(continues: Bool = true, keepsSpare: Bool = false, timeouts: Timeouts = Timeouts(), log: LiveRunLog? = nil,
         connect: @escaping @Sendable () throws -> any AgentChannel) {
        (self.continues, self.keepsSpare, self.timeouts, self.log, self.connect) = (continues, keepsSpare, timeouts, log, connect)
    }

    deinit {
        spare?.channel.close()
        current?.channel.close()
    }

    var name: String { "Claude Code" }
    var isReady: Bool { lock.withLock { spare?.state == .open || current?.state == .open } }
    var stats: TransportStats { lock.withLock { numbers } }
    /// A second message waits for the end of the first reply, which would come too late for a correction.
    func steering() -> LiveSteering? { nil }

    // MARK: Processes

    func open() {
        if lock.withLock({ current == nil }) { launch() }
    }

    func close() {
        let links = lock.withLock { () -> [Link] in
            closed = true
            return [spare, current].compactMap { $0 }
        }
        links.forEach { end($0, "session_ended") }
    }

    private func launch() {
        let new = lock.withLock { () -> Link? in
            guard !closed, spare == nil else { return nil }
            count += 1
            numbers.launches += 1
            problem = nil
            do { spare = Link(number: count, channel: try connect()) } catch { problem = ProviderError.from(error) }
            return spare
        }
        guard let new else { return }
        Task.detached(priority: .userInitiated) { [weak self] in await self?.prepare(new) }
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
                } catch { self?.end(link, "connection_lost", isLoss: true) }
            }
            let catalog = try ClaudeCode.catalog(try await hello(link))
            let ready = nowMs()
            let isOpen = lock.withLock { () -> Bool in
                (numbers.processMs, numbers.initializeMs) = (launched - link.madeAt, ready - launched)
                guard link.state == .opening else { return false }
                (link.state, link.catalog) = (.open, catalog)
                return true
            }
            guard isOpen else { return }
            log?.write("socket_opened", ["connect_ms": ready - link.madeAt, "process_ms": launched - link.madeAt, "initialize_ms": ready - launched])
        } catch {
            lock.withLock { if spare === link { problem = (error as? ProviderError) ?? ClaudeCode.failure } }
            end(link, "handshake", isLoss: true)
        }
    }

    /// The first message, which official clients also begin with. The answer names the account and the models.
    private func hello(_ link: Link) async throws -> Object {
        let text = try encode(["type": "control_request", "request_id": "hello", "request": ["subtype": "initialize"]])
        let limit = timeouts.setup
        let watchdog = Task.detached { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(limit * 1_000_000))
            self?.end(link, "no_answer", isLoss: true)
        }
        defer { watchdog.cancel() }
        let packet = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Packet, Error>) in
            let isOpen = lock.withLock { () -> Bool in
                guard link.state != .closed else { return false }
                link.hello = done
                return true
            }
            guard isOpen else { return done.resume(throwing: Lost()) }
            Task.detached(priority: .userInitiated) { [weak self] in
                do { try await link.channel.send(text) } catch { self?.end(link, "connection_lost", isLoss: true) }
            }
        }
        guard packet.fields["subtype"] as? String == "success", let answer = packet.fields["response"] as? Object else { throw ClaudeCode.failure }
        return answer
    }

    /// `reason` is one of the fixed names in `TraceSchema`. Only the first one counts. A loss is an end nobody here wanted.
    private func end(_ link: Link, _ reason: String, isLoss: Bool = false) {
        let (hello, inbox, ended, restart) = lock.withLock { () -> (CheckedContinuation<Packet, Error>?, Inbox?, [String: Any]?, Bool) in
            guard link.state != .closed else { return (nil, nil, nil, false) }
            let now = nowMs(), wasOpen = link.state == .open
            link.state = .closed
            if spare === link { spare = nil }
            if current === link { current = nil }
            if isLoss { losses += 1 }
            defer { (link.hello, link.inbox) = (nil, nil) }
            return (link.hello, link.inbox, ["reason": reason, "alive_ms": now - link.madeAt, "idle_ms": now - link.usedAt, "requests": link.requests],
                    // Come back before the next request needs it, unless it never worked.
                    isLoss && !closed && wasOpen && spare == nil && losses <= Self.maxLosses)
        }
        guard let ended else { return }
        log?.write("socket_closed", ended)
        link.channel.close()
        hello?.resume(throwing: Lost())
        inbox?.finish(throwing: Lost())
        if restart {
            lock.withLock { numbers.recoveries += 1 }
            launch()
        }
    }

    /// The spare, once it is up.
    private func ready() async throws -> Link {
        launch()
        let deadline = nowMs() + timeouts.setup * 2
        while true {
            try Task.checkCancellation()
            let (link, state, isClosed, problem) = lock.withLock { (spare, spare?.state, closed, self.problem) }
            if isClosed { throw CancellationError() }
            guard let link, state != .closed else { throw problem ?? ClaudeCode.failure }
            if state == .open { return link }
            guard nowMs() < deadline else {
                end(link, "handshake", isLoss: true)
                throw ProviderError.timeout
            }
            try await Task.sleep(nanoseconds: 3_000_000)
        }
    }

    /// Makes the spare the current conversation. Nothing goes on from the one before it.
    private func take() async throws -> Link {
        while true {
            let link = try await ready()
            let (isTaken, old) = lock.withLock { () -> (Bool, Link?) in
                guard spare === link, link.state == .open else { return (false, nil) }
                defer { (spare, current) = (nil, link) }
                return (true, current)
            }
            if let old { end(old, "replaced") }
            if isTaken { return link }
        }
    }

    func catalog() async throws -> ClaudeCatalog {
        let link = try await ready()
        guard let catalog = lock.withLock({ link.catalog }), !catalog.models.isEmpty else { throw ClaudeCode.failure }
        return catalog
    }

    // MARK: Messages

    private func encode(_ object: Object) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes), as: UTF8.self)
    }

    private func route(_ text: String, _ link: Link) {
        // A lost piece could make a different command out of the rest of its line.
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object else {
            return end(link, "connection_lost", isLoss: true)
        }
        if fields["type"] as? String == "control_response" {
            let hello = lock.withLock { () -> CheckedContinuation<Packet, Error>? in
                defer { link.hello = nil }
                return link.hello
            }
            hello?.resume(returning: Packet(fields: fields["response"] as? Object ?? [:]))
            return
        }
        let (inbox, isOverLimit) = lock.withLock { () -> (Inbox?, Bool) in
            link.usedAt = nowMs()
            if fields["type"] as? String == "rate_limit_event", let info = fields["rate_limit_info"] as? Object {
                link.isOverLimit = info["status"] as? String == "rejected"
            }
            return (link.inbox, link.isOverLimit)
        }
        if let inbox, let event = Self.event(fields, isOverLimit: isOverLimit) { inbox.yield(event) }
    }

    /// Only streamed text is ever a reply. Errors come as whole assistant messages, which must not be read as commands.
    private static func event(_ fields: Object, isOverLimit: Bool) -> Event? {
        switch fields["type"] as? String {
        case "stream_event":
            guard fields["parent_tool_use_id"] as? String == nil, let event = fields["event"] as? Object else { return .failed(ClaudeCode.failure) }
            switch event["type"] as? String {
            case "message_start": return .began((event["message"] as? Object)?["id"] as? String ?? "")
            case "content_block_start":
                let kind = (event["content_block"] as? Object)?["type"] as? String
                return ["text", "thinking", "redacted_thinking"].contains(kind) ? (kind == "text" ? nil : .thought) : .failed(ClaudeCode.failure)
            case "content_block_delta":
                let delta = event["delta"] as? Object
                switch delta?["type"] as? String {
                case "text_delta": return (delta?["text"] as? String).map { .text($0) } ?? .failed(ClaudeCode.failure)
                case "thinking_delta", "signature_delta": return .thought
                default: return .failed(ClaudeCode.failure)
                }
            case "message_delta": return .stopping((event["delta"] as? Object)?["stop_reason"] as? String)
            default: return nil
            }
        case "system":
            switch fields["subtype"] as? String {
            case "init":
                // Asked again with every message: the sign-in can change while the process runs.
                let key = fields["apiKeySource"] as? String ?? "none", tools = fields["tools"] as? [Any] ?? []
                return key != "none" ? .failed(ClaudeCode.billed) : tools.isEmpty ? nil : .failed(ClaudeCode.failure)
            case "api_retry":
                let status = fields["error_status"] as? Int
                guard [401, 403].contains(status) || fields["attempt"] as? Int ?? 0 > maxServerRetries else { return nil }
                return .failed(ClaudeCode.problem(status: status, overLimit: isOverLimit))
            default: return nil
            }
        case "result":
            if fields["is_error"] as? Bool == true || fields["subtype"] as? String != "success" {
                return .failed(ClaudeCode.problem(status: fields["api_error_status"] as? Int, overLimit: isOverLimit))
            }
            return .ended(fields)
        // A permission or anything else the CLI asks for. It has no tools, so there is nothing to allow.
        case "control_request": return .failed(ClaudeCode.failure)
        default: return nil
        }
    }

    // MARK: Requests

    func respond(_ request: LiveRequest, steering: LiveSteering? = nil, log: LiveRunLog?, onFirst: () -> Void,
                 onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        try await converse(chain: request.chain, pictures: { request.pictures(chained: $0 != nil) }, earlier: request.earlier.count,
                           content: request.claudeContent, log: log, onFirst: onFirst, onLine: onLine)
    }

    /// One message on its own.
    func ask(_ content: [Object], onFirst: () -> Void, onLine: (String) -> Void) async throws {
        _ = try await converse(chain: nil, pictures: { _ in 1 }, earlier: 0, content: { _ in content }, log: log, onFirst: onFirst, onLine: onLine)
    }

    private func converse(chain wanted: LiveSocket.Chain?, pictures: (LiveSocket.Chain?) -> Int, earlier: Int,
                          content: (LiveSocket.Chain?) -> [Object], log: LiveRunLog?, onFirst: () -> Void,
                          onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        var chain = wanted, isRetry = false
        while true {
            try Task.checkCancellation()
            let began = nowMs()
            do {
                var link: Link?
                if let known = chain, known.pictures + pictures(known) <= ClaudeCode.maxPictures {
                    link = lock.withLock { current?.number == known.link && current?.state == .open && current?.inbox == nil ? current : nil }
                }
                if link == nil { chain = nil }
                let conversation: Link
                if let link { conversation = link } else { conversation = try await take() }
                return try await exchange(content(chain), chain, conversation, pictures: (chain?.pictures ?? 0) + pictures(chain),
                                          earlier: chain == nil ? earlier : 0, connectMs: nowMs() - began, log: log, onFirst: onFirst, onLine: onLine)
            } catch let retry as Retry {
                if Task.isCancelled || lock.withLock({ closed }) { throw CancellationError() }
                guard !isRetry else { throw retry.failure }
                log?.write("request_retried", ["reason": retry.reason])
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

    private func exchange(_ content: [Object], _ chain: LiveSocket.Chain?, _ link: Link, pictures: Int, earlier: Int, connectMs: Double,
                          log: LiveRunLog?, onFirst: () -> Void, onLine: (String) -> Void) async throws -> LiveSocket.Chain? {
        let encoding = nowMs()
        let message = try encode(["type": "user", "message": ["role": "user", "content": content] as Object, "parent_tool_use_id": NSNull()])
        let sent = nowMs()
        let (events, inbox) = AsyncThrowingStream<Event, Error>.makeStream()
        let isOpen = lock.withLock { () -> Bool in
            guard link.state == .open, !Task.isCancelled else { return false }
            link.inbox = inbox
            (link.requests, link.usedAt) = (link.requests + 1, sent)
            numbers.requests += 1
            // The process was up before the request, unless it had to wait for it.
            if connectMs < 50 { numbers.reused += 1 }
            if chain != nil { numbers.continued += 1 }
            numbers.encodeMs = sent - encoding
            return true
        }
        guard isOpen else {
            end(link, "abandoned")
            try Task.checkCancellation()
            throw Retry(reason: "connection_lost", failure: .streamEnded)
        }
        var isComplete = false
        defer {
            lock.withLock { link.inbox = nil }
            // Also after a failure: nobody knows what the model made of the turn.
            if !isComplete { end(link, "abandoned") } else if !continues { end(link, "replaced") }
        }
        log?.write("request_sent", ["transport": "cli", "host": "anthropic", "reused": connectMs < 50, "chained": chain != nil,
                                    "connect_ms": connectMs, "encode_ms": sent - encoding, "body_bytes": message.utf8.count,
                                    "earlier_screens": earlier])
        // Sending cannot be cancelled, so it must not hold up a correction.
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try await link.channel.send(message)
                let took = nowMs() - sent
                self?.lock.withLock { self?.numbers.dispatchMs = took }
                log?.write("request_uploaded", ["dispatch_ms": took])
            } catch { self?.end(link, "connection_lost", isLoss: true) }
        }
        // While the model works, not after: the spare must be there when a correction comes.
        if keepsSpare { launch() }
        let clock = Clock(), timeouts = timeouts
        let watchdog = Task.detached {
            while !Task.isCancelled {
                let (last, any) = clock.state, left = last + (any ? timeouts.gap : timeouts.firstOutput) - nowMs()
                guard left > 0 else { return inbox.finish(throwing: Silence()) }
                try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000))
            }
        }
        defer { watchdog.cancel() }

        var reply = AgentReply(service: "Claude", failure: ClaudeCode.failure), turn: String?, reason: String?, hasThought = false
        do {
            for try await event in events {
                clock.touch()
                try Task.checkCancellation()
                switch event {
                case .began(let id):
                    // The CLI began the reply again. Its first lines have already run and must not run twice.
                    guard !reply.hasOutput else { throw ProviderError.streamEnded }
                    if turn == nil { log?.write("request_accepted") }
                    turn = id
                case .thought:
                    if !hasThought { log?.write("first_thought") }
                    hasThought = true
                case .failed(let error):
                    // A process whose sign-in is gone may never get it back. New ones read what the user has done since.
                    if error == ClaudeCode.signedOut || error == ClaudeCode.billed, let spare = lock.withLock({ spare }) { end(spare, "handshake") }
                    throw error
                case .text(let text):
                    guard !text.isEmpty else { continue }
                    if !reply.hasOutput {
                        log?.write("first_output")
                        onFirst()
                    }
                    try reply.take(text, message: turn, onLine: onLine)
                case .stopping(let why): reason = why
                case .ended(let result):
                    try reply.finish(reason ?? result["stop_reason"] as? String, onLine: onLine)
                    isComplete = true
                    finished(result["usage"] as? Object, took: nowMs() - sent, log: log)
                    let goesOn = lock.withLock { () -> Bool in
                        losses = 0
                        return link.state == .open && current === link
                    }
                    guard continues, goesOn, pictures < ClaudeCode.maxPictures else { return nil }
                    return LiveSocket.Chain(responseID: String(link.number), lane: "cli", link: link.number, pictures: pictures, lines: reply.lines)
                }
            }
        } catch is Lost {
            try Task.checkCancellation()
            if lock.withLock({ closed }) { throw CancellationError() }
            throw reply.hasOutput ? ProviderError.streamEnded : Retry(reason: "connection_lost", failure: .streamEnded)
        } catch is Silence {
            end(link, "no_answer", isLoss: true)
            throw ProviderError.timeout
        }
        try Task.checkCancellation()
        throw ProviderError.streamEnded
    }

    private func finished(_ usage: Object?, took: Double, log: LiveRunLog?) {
        let fresh = usage?["input_tokens"] as? Int, cached = usage?["cache_read_input_tokens"] as? Int
        let written = usage?["cache_creation_input_tokens"] as? Int, output = usage?["output_tokens"] as? Int
        let thought = (usage?["output_tokens_details"] as? Object)?["thinking_tokens"] as? Int
        // Everything the model was given, as the other providers count it.
        let input = fresh.map { $0 + (cached ?? 0) + (written ?? 0) }
        var fields: [String: Any] = [:]
        fields["input_tokens"] = input
        fields["cached_tokens"] = cached
        fields["output_tokens"] = output
        fields["thought_tokens"] = thought
        var speed: Double?
        if let output, output > 0, took > 0 {
            speed = Double(output) / took * 1000
            fields["tokens_per_s"] = (speed! * 10).rounded() / 10
        }
        lock.withLock {
            (numbers.inputTokens, numbers.cachedTokens, numbers.thoughtTokens) = (input, cached, thought)
            if let speed { (numbers.outputTokens, numbers.tokensPerSecond) = (output, speed) }
        }
        log?.write("response_done", fields)
    }
}
