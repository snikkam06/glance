import Foundation
import Providers

/// The model provider chosen in Connect a Model.
enum ProviderChoice: String, CaseIterable, Identifiable, Sendable {
    case openAI = "openai"
    case antigravity
    case local = "local"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openAI: return "OpenAI"
        case .antigravity: return "Gemini"
        case .local: return "Local model"
        }
    }
}

/// Settings from Connect a Model. An OpenAI key that passed Check Model is kept in the Keychain;
/// provider, model, effort, and local server settings are kept between launches in UserDefaults.
struct ProviderDraft: Equatable {
    static let host = "api.openai.com"
    static let environmentName = "OPENAI_API_KEY"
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
        case .openAI, .antigravity: return true
        case .local: return false
        }
    }

    /// The provider's name in short notices.
    var service: String { provider == .antigravity ? "Gemini" : plan ? "ChatGPT" : "OpenAI" }

    /// Live Mode sends more requests, so it is offered only as part of a plan.
    var offersLiveMode: Bool { provider == .antigravity || provider == .openAI && plan }

    /// Destination host/address shown in the footer disclosure.
    var destinationAddress: String {
        switch provider {
        case .openAI:
            return Self.host
        case .antigravity: return ModelProvider.antigravity.destinationAddress
        case .local:
            let port = parsedLocalPort ?? ModelProvider.defaultLocalPort
            return "\(ModelProvider.localHost):\(port)"
        }
    }

    /// A pasted OpenAI key wins over `OPENAI_API_KEY`. Never reads or returns a key when Local is selected.
    func resolvedKey(environment: [String: String]) -> String? {
        guard provider == .openAI else { return nil }
        if plan { return connected ? PlanAccess.reference : nil }
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        let stored = environment[Self.environmentName]?.trimmingCharacters(in: .whitespacesAndNewlines)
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
                                           geminiThinking: geminiThinking))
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
    case unsupportedEffort
    case invalidLocalPort
    case missingLocalModel
    case invalidConfig(String)

    var message: String {
        switch self {
        case .missingModel: return "Enter an OpenAI model that can read images."
        case .missingKey: return "Paste an OpenAI key, or launch Glance with \(ProviderDraft.environmentName) set."
        case .unsupportedEffort: return "This model does not take that reasoning effort. Choose another one."
        case .invalidLocalPort: return "Enter a port between 1 and 65535 for the local server on 127.0.0.1."
        case .missingLocalModel: return "Enter the model name served by your local server."
        case .invalidConfig(let reason): return reason
        }
    }
}
