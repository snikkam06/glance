import Foundation
import LiveBrain
import Providers

/// The model provider chosen in Connect a Model.
enum ProviderChoice: String, CaseIterable, Identifiable, Sendable {
    case openAI = "openai"
    case antigravity
    case claude
    case local = "local"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openAI: return "OpenAI"
        case .antigravity: return "Gemini"
        case .claude: return "Claude"
        case .local: return "Local model"
        }
    }

    /// Requests go through a CLI the user has signed in to with their own plan.
    var usesAgentCLI: Bool { self == .antigravity || self == .claude }

    /// Who receives screens and text, for short notices.
    var company: String {
        switch self {
        case .openAI: return "OpenAI"
        case .antigravity: return "Google"
        case .claude: return "Anthropic"
        case .local: return "your local server"
        }
    }
}

/// Settings from Connect a Model. A key that passed Check Model is kept in the Keychain, one for each company;
/// provider, model, effort, and local server settings are kept between launches in UserDefaults.
struct ProviderDraft: Equatable {
    static let host = "api.openai.com"
    static let environmentName = "OPENAI_API_KEY"
    static let claudeEnvironmentName = "ANTHROPIC_API_KEY"
    static let defaultModel = OpenAIModel.terra.id

    var provider: ProviderChoice = .openAI
    /// Another OpenAI model starts at `low` again, so it never keeps an effort it does not take, and a higher one is a new choice.
    var model = ProviderDraft.defaultModel { didSet { if model != oldValue { effort = .standard } } }
    var speed = ServiceSpeed.fast
    var plan = false
    var connected = false
    var key = ""
    var effort = ReasoningEffort.standard
    /// Port for `http://127.0.0.1:<port>/v1/chat/completions`.
    var localPort = String(ModelProvider.defaultLocalPort)
    var localModel = ""
    var geminiModel = ""
    var geminiThinking: String?
    /// A name Claude Code knows, such as `sonnet`, and an effort that model takes.
    var claudeModel = ""
    var claudeEffort: String?
    /// Claude with an API key, which only the user chooses. The plan's own model and effort are kept apart from these.
    var claudeKeyed = false
    var claudeKey = ""
    var claudeAPIModel = ClaudeModel.opus.id
    var claudeAPIEffort = ClaudeModel.efforts[0]

    var usesClaudeKey: Bool { provider == .claude && claudeKeyed }

    /// The pasted key of the chosen provider, if it is one that takes a key.
    var typedKey: String {
        (usesClaudeKey ? claudeKey : provider == .openAI && !plan ? key : "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// What the effort picker offers for the OpenAI model.
    var efforts: [ReasoningEffort] { OpenAIModel.efforts(for: model) }

    /// Validated port number for the local server, or `nil` when empty or out of range.
    var parsedLocalPort: Int? {
        let trimmed = localPort.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber),
              let port = Int(trimmed), ModelProvider.validPortRange.contains(port) else { return nil }
        return port
    }

    /// Whether voice transcription is available for the chosen provider.
    var supportsVoice: Bool {
        switch provider {
        case .openAI, .antigravity, .claude: return true
        case .local: return false
        }
    }

    /// The provider's name in short notices.
    var service: String { provider.usesAgentCLI ? provider.title : plan ? "ChatGPT" : "OpenAI" }

    /// Live Mode sends more requests, so an OpenAI key goes without it. Claude works alike with a plan and with a key.
    var offersLiveMode: Bool { provider.usesAgentCLI || provider == .openAI && plan }

    /// Destination host/address shown in the footer disclosure.
    var destinationAddress: String {
        switch provider {
        case .openAI:
            return Self.host
        case .antigravity: return ModelProvider.antigravity.destinationAddress
        case .claude: return (claudeKeyed ? ModelProvider.claudeAPI : .claude).destinationAddress
        case .local:
            let port = parsedLocalPort ?? ModelProvider.defaultLocalPort
            return "\(ModelProvider.localHost):\(port)"
        }
    }

    /// A pasted key wins over the one from the launch environment. Never reads or returns a key when Local, Gemini or the
    /// Claude plan is selected, and never one company's key for the other.
    func resolvedKey(environment: [String: String]) -> String? {
        guard provider == .openAI || usesClaudeKey else { return nil }
        if provider == .openAI, plan { return connected ? PlanAccess.reference : nil }
        if !typedKey.isEmpty { return typedKey }
        let stored = environment[usesClaudeKey ? Self.claudeEnvironmentName : Self.environmentName]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return stored?.isEmpty == false ? stored : nil
    }

    func config(environment: [String: String], localCoordinates: CoordinateSpace = .standard) -> Result<ProviderConfig, SetupProblem> {
        switch provider {
        case .openAI:
            let name = model.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return .failure(.missingModel) }
            guard let apiKey = resolvedKey(environment: environment) else { return .failure(.missingKey) }
            let config = ProviderConfig(provider: .openAI, model: name, apiKey: apiKey, effort: effort, speed: speed)
            guard config.supportsEffort else { return .failure(.unsupportedEffort) }
            return .success(config)
        case .antigravity:
            guard !geminiModel.isEmpty else { return .failure(.invalidConfig("Choose a Gemini model first.")) }
            return .success(ProviderConfig(provider: .antigravity, model: geminiModel, coordinates: .thousandths,
                                           thinking: geminiThinking))
        case .claude:
            if claudeKeyed {
                guard let apiKey = resolvedKey(environment: environment) else { return .failure(.missingClaudeKey) }
                return .success(ProviderConfig(provider: .claudeAPI, model: claudeAPIModel, apiKey: apiKey, thinking: claudeAPIEffort))
            }
            guard !claudeModel.isEmpty else { return .failure(.invalidConfig("Choose a Claude model first.")) }
            return .success(ProviderConfig(provider: .claude, model: claudeModel, thinking: claudeEffort))
        case .local:
            guard let port = parsedLocalPort else { return .failure(.invalidLocalPort) }
            let name = localModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return .failure(.missingLocalModel) }
            let config = ProviderConfig(provider: .local(port: port), model: name, apiKey: nil,
                                        effort: .standard, coordinates: localCoordinates)
            do {
                try config.validate()
                return .success(config)
            } catch let error as ProviderError {
                return .failure(.invalidConfig(error.errorDescription ?? "The local model settings are not valid."))
            } catch {
                return .failure(.invalidConfig(error.localizedDescription))
            }
        }
    }
}

extension ProviderDraft {
    /// Takes the wanted model and effort if the account has them. Otherwise it starts with Sonnet and the lowest effort,
    /// as the user waits for every reply.
    mutating func chooseClaude(_ id: String, effort: String, from catalog: ClaudeCatalog) {
        guard let model = catalog.models.first(where: { $0.id == id }) ?? catalog.models.first(where: { $0.id == "sonnet" })
                ?? catalog.models.first else { return }
        claudeModel = model.id
        claudeEffort = model.efforts.contains(effort) ? effort : model.efforts.first
    }

    /// Settings kept from an earlier launch. Nothing kept, or nothing the OpenAI model takes, starts as a new setup.
    init(provider: String? = nil, model: String?, effort: String?,
         localPort: String? = nil, localModel: String? = nil) {
        self.init()
        if let chosen = provider.flatMap(ProviderChoice.init(rawValue:)) { self.provider = chosen }
        if let model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.model = model }
        if let kept = effort.flatMap(ReasoningEffort.init(rawValue:)), efforts.contains(kept) { self.effort = kept }
        if let port = localPort?.trimmingCharacters(in: .whitespacesAndNewlines), !port.isEmpty { self.localPort = port }
        if let localModel { self.localModel = localModel }
    }
}

enum SetupProblem: Error, Equatable {
    case missingModel
    case missingKey
    case missingClaudeKey
    case unsupportedEffort
    case invalidLocalPort
    case missingLocalModel
    case invalidConfig(String)

    var message: String {
        switch self {
        case .missingModel: return "Enter an OpenAI model that can read images."
        case .missingKey: return "Paste an OpenAI key, or launch Glance with \(ProviderDraft.environmentName) set."
        case .missingClaudeKey: return "Paste an Anthropic key, or launch Glance with \(ProviderDraft.claudeEnvironmentName) set."
        case .unsupportedEffort: return "This model does not take that reasoning effort. Choose another one."
        case .invalidLocalPort: return "Enter a port between 1 and 65535 for the local server on 127.0.0.1."
        case .missingLocalModel: return "Enter the model name served by your local server."
        case .invalidConfig(let reason): return reason
        }
    }
}
