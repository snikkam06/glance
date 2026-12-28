import CoreGraphics
import Foundation

/// The `reasoning.effort` an Execute task sends: how much the model reasons before each step. Nothing else about the
/// request changes: not the picture, not the service tier, and not the model check or warm-up, which always send `low`.
public enum ReasoningEffort: String, CaseIterable, Sendable {
    case noReasoning = "none", low, medium, high, xhigh, max

    /// Every model offered here supports it, and it was the only setting before there was a choice.
    public static let standard = ReasoningEffort.low
}

/// How the model expresses screen coordinates in its replies.
public enum CoordinateSpace: String, CaseIterable, Sendable {
    /// Image pixels of the screenshot shown to the model (default).
    case pixels
    /// Normalized 0–1000 coordinates across the screenshot width and height.
    case thousandths

    public static let standard = CoordinateSpace.pixels

    /// Converts a point from this coordinate space into pixels of `imageSize`.
    /// For `.thousandths`, rejects non-finite values and values outside `0...1000`, and maps `1000` to the last valid pixel.
    public func pointToPixels(x: Double, y: Double, imageSize: CGSize) -> (x: Double, y: Double)? {
        switch self {
        case .pixels:
            return (x, y)
        case .thousandths:
            guard x.isFinite, y.isFinite,
                  x >= 0, x <= 1000, y >= 0, y <= 1000,
                  imageSize.width > 0, imageSize.height > 0 else { return nil }
            let px = x == 1000 ? imageSize.width - 1 : x * imageSize.width / 1000.0
            let py = y == 1000 ? imageSize.height - 1 : y * imageSize.height / 1000.0
            return (px, py)
        }
    }

    /// Converts a `CGPoint` from this coordinate space into pixels of `imageSize`.
    public func pointToPixels(_ point: CGPoint, imageSize: CGSize) -> CGPoint? {
        guard let scaled = pointToPixels(x: point.x, y: point.y, imageSize: imageSize) else { return nil }
        return CGPoint(x: scaled.x, y: scaled.y)
    }

    /// Converts a rectangle (such as an `inspect` region) from this coordinate space into pixels of `imageSize`.
    public func rectToPixels(_ rect: CGRect, imageSize: CGSize) -> CGRect? {
        switch self {
        case .pixels:
            return rect
        case .thousandths:
            guard rect.minX.isFinite, rect.minY.isFinite, rect.width.isFinite, rect.height.isFinite,
                  rect.minX >= 0, rect.minY >= 0, rect.width > 0, rect.height > 0,
                  rect.maxX <= 1000, rect.maxY <= 1000,
                  imageSize.width > 0, imageSize.height > 0 else { return nil }
            return CGRect(
                x: rect.minX * imageSize.width / 1000.0,
                y: rect.minY * imageSize.height / 1000.0,
                width: rect.width * imageSize.width / 1000.0,
                height: rect.height * imageSize.height / 1000.0
            )
        }
    }
}

/// The API wire format a model provider speaks.
public enum WireFormat: String, Equatable, Sendable {
    /// OpenAI Responses API over WebSocket with stateless HTTPS SSE fallback.
    case responses
    /// OpenAI-compatible stateless streaming Chat Completions (`POST /v1/chat/completions`).
    case chatCompletions
    /// Agent Client Protocol over the Antigravity CLI's standard streams.
    case acp
    /// The Claude Code CLI's streaming JSON over its standard streams.
    case claudeCode
    /// Anthropic's streaming Messages API over HTTPS.
    case messages

    public var pathSuffix: String {
        switch self {
        case .acp, .claudeCode: return ""
        case .responses: return "/responses"
        case .messages: return "/messages"
        case .chatCompletions: return "/chat/completions"
        }
    }
}

/// Where model requests go and what capabilities that provider supports.
/// Adding another provider later is a new case here rather than a new code path through the app.
public enum ModelProvider: Equatable, Sendable {
    public static let openAIBaseURL = "https://api.openai.com/v1"
    public static let anthropicBaseURL = "https://api.anthropic.com/v1"
    public static let localHost = "127.0.0.1"
    public static let defaultLocalPort = 8080
    public static let validPortRange = 1...65535

    case openAI
    case antigravity
    /// The user's own Claude Code CLI, signed in with their Claude plan.
    case claude
    /// Claude on Anthropic's own API, billed to the user's API key.
    case claudeAPI
    /// A local OpenAI-compatible Chat Completions server fixed to `http://127.0.0.1:<port>/v1/chat/completions`.
    case local(port: Int = ModelProvider.defaultLocalPort)

    /// Stable identifier for persistence and diagnostics.
    public var id: String {
        switch self {
        case .openAI: return "openai"
        case .antigravity: return "antigravity"
        case .claude: return "claude"
        case .claudeAPI: return "anthropic"
        case .local: return "local"
        }
    }

    /// Base URL string (without trailing slash).
    public var baseURLString: String {
        switch self {
        case .antigravity: return "acp://antigravity"
        case .claude: return "claude-code://anthropic"
        case .openAI: return Self.openAIBaseURL
        case .claudeAPI: return Self.anthropicBaseURL
        case .local(let port): return "http://\(Self.localHost):\(port)/v1"
        }
    }

    /// Request destination (an agent CLI uses an in-memory URL) for this provider's wire format, or `nil` when invalid.
    public var endpoint: URL? {
        switch self {
        case .antigravity, .claude: return URL(string: baseURLString)
        case .openAI, .claudeAPI:
            return URL(string: baseURLString + wireFormat.pathSuffix)
        case .local(let port):
            guard Self.validPortRange.contains(port) else { return nil }
            return URL(string: "http://\(Self.localHost):\(port)/v1/chat/completions")
        }
    }

    /// Whether requests require and send an API key.
    public var requiresKey: Bool {
        switch self {
        case .openAI, .claudeAPI: return true
        case .local, .antigravity, .claude: return false
        }
    }

    /// Wire format spoken by this provider.
    public var wireFormat: WireFormat {
        switch self {
        case .openAI: return .responses
        case .antigravity: return .acp
        case .claude: return .claudeCode
        case .claudeAPI: return .messages
        case .local: return .chatCompletions
        }
    }

    /// Whether LiveBrain opens a Responses WebSocket for this provider.
    public var usesWebSocket: Bool { wireFormat == .responses }

    /// Whether requests go through a CLI the user has installed and signed in to with their own plan.
    public var usesAgentCLI: Bool { self == .antigravity || self == .claude }

    /// Whether partial speech may be sent for a read-only preview while the user is still talking.
    public var supportsPreviews: Bool {
        switch self {
        case .openAI, .antigravity, .claude, .claudeAPI: return true
        case .local: return false
        }
    }

    /// Whether the provider accepts OpenAI's `reasoning.effort`.
    public var supportsReasoning: Bool {
        switch self {
        case .openAI: return true
        case .local, .antigravity, .claude, .claudeAPI: return false
        }
    }

    /// Whether the provider accepts `service_tier` (and participates in `TierMemory`).
    public var supportsServiceTier: Bool {
        switch self {
        case .openAI: return true
        case .local, .antigravity, .claude, .claudeAPI: return false
        }
    }

    /// Whether the app sends connection warm-up requests for this provider.
    public var supportsWarmUp: Bool {
        switch self {
        case .openAI: return true
        case .local, .antigravity, .claude, .claudeAPI: return false
        }
    }

    /// Whether voice transcription is available when this provider is selected.
    public var supportsVoice: Bool {
        switch self {
        case .openAI, .antigravity, .claude, .claudeAPI: return true
        case .local: return false
        }
    }

    /// Whether this provider is fixed to loopback on this Mac.
    public var isLocal: Bool {
        switch self {
        case .openAI, .antigravity, .claude, .claudeAPI: return false
        case .local: return true
        }
    }

    /// Request timeout in seconds. Local models may need time to load weights.
    public var requestTimeout: TimeInterval {
        switch self {
        case .openAI, .claudeAPI: return 60
        case .antigravity, .claude: return 120
        case .local: return 300
        }
    }

    /// Destination host that receives screenshots and instructions.
    public var destinationHost: String {
        switch self {
        case .antigravity: return "Google Antigravity"
        case .claude: return "Anthropic"
        case .openAI: return "api.openai.com"
        case .claudeAPI: return "api.anthropic.com"
        case .local: return Self.localHost
        }
    }

    /// Host and port (when non-default) for user-facing notices and disclosures.
    public var destinationAddress: String {
        switch self {
        case .antigravity: return "Google Antigravity"
        case .claude: return "Anthropic"
        case .openAI: return "api.openai.com"
        case .claudeAPI: return "api.anthropic.com"
        case .local(let port): return "\(Self.localHost):\(port)"
        }
    }

    /// Checks provider-specific constraints without touching the network.
    public func validate() throws {
        switch self {
        case .openAI, .antigravity, .claude, .claudeAPI:
            return
        case .local(let port):
            guard Self.validPortRange.contains(port) else {
                throw ProviderError.invalidConfig("The local server port must be between 1 and 65535.")
            }
        }
    }
}

/// A model setup offers by name, with the fixed efforts its OpenAI model page lists.
public struct OpenAIModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let efforts: [ReasoningEffort]

    /// From developers.openai.com/api/docs/models, December 2026. Sol and Astra reject `none`.
    public static let terra = OpenAIModel(id: "gpt-6.1-terra", name: "GPT-6.1 Terra", efforts: ReasoningEffort.allCases)
    public static let sol = OpenAIModel(id: "gpt-6.2-sol", name: "GPT-6.2 Sol", efforts: [.low, .medium, .high, .xhigh, .max])
    public static let astra = OpenAIModel(id: "gpt-6.3-astra", name: "GPT-6.3 Astra", efforts: [.low, .medium, .high, .xhigh, .max])
    public static let offered = [terra, sol, astra]

    /// The efforts a model may be sent. A model typed by hand gets what setup offered before it listed models:
    /// `low`, and `none` for someone who knows the model takes it.
    public static func efforts(for model: String) -> [ReasoningEffort] {
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return offered.first { $0.id == name }?.efforts ?? [.noReasoning, .low]
    }
}

/// A Claude model setup offers with an API key. Names and efforts are from Anthropic's model list, December 2026.
public struct ClaudeModel: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String

    public static let opus = ClaudeModel(id: "claude-opus-5-6", name: "Claude Opus 5.6")
    public static let sonnet = ClaudeModel(id: "claude-sonnet-5-6", name: "Claude Sonnet 5.6")
    public static let haiku = ClaudeModel(id: "claude-haiku-5-5", name: "Claude Haiku 5.5")
    public static let fable = ClaudeModel(id: "claude-fable-5-2", name: "Claude Fable 5.2")
    public static let offered = [opus, sonnet, haiku, fable]
    /// All of them take the same ones.
    public static let efforts = ["low", "medium", "high", "xhigh", "max"]
    /// Answers without thinking first, at low effort. Only for `--benchmark-provider`: of the offered models only Haiku
    /// can, and there it wrote its reasoning into the reply instead.
    public static let noThinking = "none"
}

/// One model connection. Lives in memory only; the key is never part of `description`,
/// `debugDescription`, mirrors, or any request other than one to a provider that requires it.
public struct ProviderConfig: Sendable, Equatable {
    public let provider: ModelProvider
    public let model: String
    public let apiKey: String?
    /// ChatGPT plan requests reject the newer "fast" spelling. The API accepts either name.
    public var wireTier: String {
        speed == .fast && apiKey == PlanAccess.reference ? "priority" : speed.rawValue
    }
    /// Requests are part of the user's signed-in ChatGPT, Google or Claude plan.
    public var usesSubscription: Bool { provider.usesAgentCLI || provider == .openAI && apiKey == PlanAccess.reference }
    /// Live Mode sends more requests, so of the keys only Claude's has it: there the plan and the key work alike.
    public var offersLiveMode: Bool { usesSubscription || provider == .claudeAPI }
    public let speed: ServiceSpeed
    public let effort: ReasoningEffort
    public let coordinates: CoordinateSpace
    /// The thinking level or effort for Gemini and Claude, in their own words.
    public let thinking: String?

    public init(provider: ModelProvider = .openAI, model: String, apiKey: String? = nil,
                effort: ReasoningEffort = .standard, speed: ServiceSpeed = .fast, coordinates: CoordinateSpace = .standard,
                thinking: String? = nil) {
        self.provider = provider
        self.model = model
        self.apiKey = provider.requiresKey ? apiKey : nil
        self.speed = speed
        self.effort = effort
        self.coordinates = coordinates
        self.thinking = thinking
    }

    /// Request destination (an agent CLI uses an in-memory URL) derived from the configured provider.
    public var endpoint: URL? { provider.endpoint }

    /// Whether the model accepts the effort, so a task is never sent one its model page leaves out.
    public var supportsEffort: Bool {
        !provider.supportsReasoning || OpenAIModel.efforts(for: model).contains(effort)
    }

    /// Host that receives pictures and instructions.
    public var destinationHost: String { provider.destinationHost }

    /// Checks everything that can be checked without the network.
    public func validate() throws {
        try provider.validate()
        let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, !name.contains(where: { $0.isNewline }) else {
            throw ProviderError.invalidConfig("The model name is empty or not valid.")
        }
        if provider.supportsReasoning, !supportsEffort {
            throw ProviderError.invalidConfig("\(model) does not take the reasoning effort \(effort.rawValue).")
        }
        if provider.requiresKey, (apiKey ?? "").isEmpty { throw ProviderError.missingKey }
    }
}

extension ProviderConfig: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        "ProviderConfig(provider: \(provider.id), model: \(model), host: \(destinationHost), key: \(apiKey == nil ? "none" : "set"))"
    }

    public var debugDescription: String { description }

    public var customMirror: Mirror {
        Mirror(self, children: ["provider": provider.id, "model": model, "host": destinationHost,
                                "key": apiKey == nil ? "none" : "redacted"])
    }
}
