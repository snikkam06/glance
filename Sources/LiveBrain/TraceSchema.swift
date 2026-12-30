import Foundation
import SkySteerCore

/// Everything a local log line may hold. Writing, reading and exporting all go through here, so a text that is not
/// one of these fixed names never gets into a file, the Task History window or an export, whatever an older log has.
enum TraceSchema {
    static let events: Set<String> = [
        "task_started", "words_used", "task_ended", "task_stopped", "send_dropped", "done_without_action",
        "text_submitted", "partial_submitted", "speech_hold", "prime_done",
        "request_sent", "first_output", "response_done", "request_failed", "stream_cancelled",
        "screen_ready", "first_thought", "request_accepted", "request_uploaded", "request_retried", "transport_fallback", "socket_opened", "socket_closed",
        "command_ready", "command_executed", "command_refused", "line_rejected", "no_command",
        // Only in logs of versions that asked for approval.
        "approval_asked", "approval_answered",
        "task_continued", "checking_result", "looked_closer", "strategy_started", "strategy_used", "navigation_recovery",
        "menu_window", "menu_change", "menu_uncertain", "menu_crop_unavailable", "navigation_blocked", "return_withheld",
        // Lengths only: notes and answers are task content.
        "note_kept", "answer_given",
        // The talk key, and the moment the words said with it were back.
        "talk_pressed", "talk_released", "talk_cancelled", "talk_final",
        // Which build ran, in `build`.
        "session_started",
        // Sound without words held a task, which then went on.
        "speech_released",
        // The model wrote finish stuck and was sent back to try another way, with `pushbacks` and the new `effort`.
        "stuck_pushed_back",
        // The task went on by itself instead of waiting for Continue, with `reason` and how often so far.
        "task_recovered",
        // The task listened to what the Mac plays: how much there was and how many pictures went along.
        "listen_started", "listen_ended",
    ]

    /// Moments on the monotonic clock. An export gives them relative to the start of the task.
    static let moments: Set<String> = ["t_ms", "sent_ms", "frame_ms", "ready_ms", "started_ms", "partial_ms", "posted_ms"]
    static let amounts: Set<String> = [
        "wait_ms", "connect_ms", "encode_ms", "body_bytes", "guard_ms", "first_output_ms", "position", "changed_cells", "patch_changed", "text_length", "posts",
        "input_tokens", "cached_tokens", "output_tokens", "action", "sent", "verified", "not_done", "line", "lines", "streak", "notes_length",
        // Of the capture behind a request, and of an agent process.
        "capture_ms", "picture_ms", "process_ms", "initialize_ms", "session_ms", "dispatch_ms", "thought_tokens", "tokens_per_s",
        "alive_ms", "idle_ms", "requests", "earlier_screens", "pushbacks", "recoveries",
        "audio_ms", "pictures",
    ]
    /// Needed to sort lines into tasks. Never exported.
    static let links: Set<String> = ["task", "request", "utterance", "wall_ms"]
    static let flags: Set<String> = ["stale", "confirmed", "dry_run", "focus_ready", "allowed", "woke_early", "typed",
                                     "reused", "chained", "unreadable", "system_pointer", "independent"]

    static let outcomes: Set<String> = ["finished", "no_action", "unverified", "asked", "previewed", "failed", "stopped", "replaced"]
    static let failures: Set<String> = [
        "missing_key", "invalid_config", "unauthorized", "forbidden", "model_not_found", "bad_request", "rate_limited",
        "quota_exceeded", "server_error", "http_status", "redirect_refused", "timeout", "cancelled", "network", "unreachable", "stream_ended",
        "invalid_response", "refused", "image_encoding",
    ]
    static let reasons = Set(Rejection.allCases.map(\.rawValue)).union(CommandError.codes).union([
        // Older logs say only that the user took over, not how.
        "takeover",
        // Why a command was refused.
        "blocked_app", "blocked_key", "cancelled", "declined", "display_changed", "focus_changed", "front_app", "half_heard",
        "no_app", "not_in_front", "open_failed", "outside", "own_window", "password", "speaking", "stale", "stopped",
        "target_changed", "unknown_target", "window_changed", "pointer_window", "unconfirmed_text",
        "held", "not_held",
        // Why a task went on by itself, besides those above.
        "unverified",
        // Why a request was cancelled.
        "words", "speech", "stop", "screen",
        // Why a request was sent again, or over HTTPS after all.
        "chain_missing", "connection_lost", "connection_limit", "tier_refused", "handshake", "no_answer", "not_supported",
        // Why a connection was closed, besides those above.
        "idle", "age", "session_ended", "abandoned", "replaced",
        // Why a reply had nothing to run.
        "empty_reply", "text_only", "no_command",
        // Why nobody was asked what the Mac plays.
        "no_sound",
    ])
    static let words: [String: Set<String>] = [
        "state": Set(ActionRecord.State.allCases.map(\.rawValue)),
        "event": events, "brain": ["live"], "name": Set(CommandSpec.all.map(\.name)).union(["open_site"]),
        "reason": reasons, "outcome": outcomes,
        "failure": failures, "transport": ["ws", "http", "acp", "cli"], "host": ["api.openai.com", "127.0.0.1", "antigravity", "anthropic", "api.anthropic.com"],
        "phase": ["direct", "planning", "working", "reviewing", "checkpoint", "recovery", "verification", "listening"],
        "sent_tier": ["auto", "default", "fast", "ultrafast", "flex", "priority", "scale", "omitted"],
        // The tier the server says it used.
        "tier": ["auto", "default", "fast", "ultrafast", "flex", "priority", "scale"],
        // Asked for in `request_sent`, reported by the server in `response_done`.
        "effort": ["none", "minimal", "low", "medium", "high", "xhigh", "max"],
    ]

    /// Nil for a line that is no known event. Unknown fields are dropped; an unknown value of a known one becomes "other".
    static func clean(_ record: [String: Any]) -> [String: TraceValue]? {
        guard let event = record["event"] as? String, events.contains(event) else { return nil }
        var result: [String: TraceValue] = [:]
        for (key, value) in record {
            if key == "build" {
                if let text = value as? String { result[key] = .word(BuildInfo.isRevision(text) ? text : "other") }
            } else if let allowed = words[key] {
                if let text = value as? String { result[key] = .word(allowed.contains(text) ? text : "other") }
            } else if let number = value as? NSNumber {
                let isFlag = CFGetTypeID(number) == CFBooleanGetTypeID()
                if flags.contains(key) {
                    if isFlag { result[key] = .flag(number.boolValue) }
                } else if !isFlag, moments.contains(key) || amounts.contains(key) || links.contains(key) {
                    // Far outside any real time or count: a damaged line.
                    if number.doubleValue.isFinite, abs(number.doubleValue) < 1e15 { result[key] = .number(number.doubleValue) }
                }
            }
        }
        return result
    }
}

public enum TraceValue: Equatable, Sendable {
    case number(Double), flag(Bool), word(String)

    var json: Any {
        switch self {
        case .number(let value):
            let rounded = (value * 1000).rounded() / 1000
            return rounded == rounded.rounded() ? Int(rounded) as Any : rounded
        case .flag(let value): return value
        case .word(let value): return value
        }
    }
}
