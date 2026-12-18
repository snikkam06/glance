import Foundation
import Providers

/// Opt-in check using the Execute request path with a generated picture and no desktop or input sink.
public enum PlanSocketCheck {
    /// A real capability probe. The first instruction and its correction are both synthetic.
    public static func steering(options: LiveOptions) async -> String {
        let socket = LiveSocket(timeouts: .init(firstEvent: 5000, gap: 7000), steers: true, singleStream: true) {
            try ResponsesSocket(apiKey: PlanAccess.reference)
        }
        defer { socket.close() }
        guard let steer = socket.steering(), steer.steer("Correction. BLUE instead.") else { return "unavailable" }
        var request = LiveRequest(options: options, history: [["role": "user", "content":
            "ORANGE"]], frame: SyntheticScreen.frame(), chain: nil)
        request.probeOnly = true
        var correct = false
        do {
            _ = try await socket.respond(request, steering: steer, log: nil, onFirst: {}, onLine: {
                correct = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "blue"
            })
            return correct ? "steering=confirmed" : "steering=unconfirmed"
        } catch is LiveSteering.Refused { return "steering=refused" }
        catch is LiveSteering.Unknown { return "steering=unacknowledged" }
        catch { return "steering=failed" }
    }

    public static func run(options: LiveOptions) async -> String {
        let socket = LiveSocket(singleStream: true) { try ResponsesSocket(apiKey: PlanAccess.reference) }
        defer { socket.close() }
        let frame = SyntheticScreen.frame()
        var chain: LiveSocket.Chain?
        var results: [String] = []
        for index in 1...3 {
            if index == 3 { chain?.waitFrame = LiveSocket.WaitFrame(frame) }
            let request = LiveRequest(options: options, history: [["role": "user", "content":
                "Instruction: This is a connection test. Reply with just the command done."]], frame: frame, chain: chain)
            let start = nowMs()
            var first: Int?
            do {
                chain = try await socket.respond(request, log: nil, onFirst: { first = Int(nowMs() - start) }, onLine: { _ in })
                guard let next = chain, let first else { return "Missing output or response ID" }
                results.append("turn=\(index) first_ms=\(first) pictures=\(next.pictures) connection=\(next.link)")
            } catch let failure as LiveSocket.Unavailable {
                return "WebSocket unavailable: \(failure.reason)"
            } catch { return "WebSocket check failed" }
        }
        return results.joined(separator: "\n")
    }
}
