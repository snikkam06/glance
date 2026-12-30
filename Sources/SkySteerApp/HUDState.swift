import Foundation
import SkySteerCore

/// What the floating capsule says. Pure value so every transition can be tested without a window.
struct HUDState: Equatable {
    enum Phase: Equatable {
        case ready, listening, planning, checking
        /// The user took over with the mouse or Esc. Stays here until the user resumes or gives a new task.
        case paused
        case blocked, stopped, failed, done
        /// The model called the task done, but nothing ran for it.
        case noAction
        /// Input was sent, but nothing shows whether it worked.
        case unverified
        /// The model needs an answer before it goes on.
        case asking
        /// The model ended the task with a reply, such as a summary. `detail` holds it.
        case answered
    }

    /// Commands can be accepted within a single display frame. Keep their visual
    /// identity through the post and screen-settle events, up to the next request.
    enum Action: Equatable { case typing, working }
    private(set) var action: Action?
    private(set) var phase: Phase = .ready
    private(set) var detail: String?
    /// Only routine progress can fold away. Keep refusals and recovery text readable.
    private(set) var routineDetail = false
    /// Where the answer in `detail` points, in global display points. Only while `phase` is `answered`.
    private(set) var anchor: CGPoint?
    private(set) var figure: [FigurePart] = []
    /// Highest run seen. Events from older runs are late and ignored.
    private(set) var run = 0
    /// A Failed or Stopped card that Listening covers while the microphone hears something. Done is not kept: it
    /// shows for a moment and then looks like Ready, so bringing it back would show it again.
    private var covered: Card?

    private struct Card: Equatable {
        let phase: Phase
        let detail: String?
    }

    var title: String {
        switch phase {
        case .ready: return "Ready"
        case .listening: return "Listening"
        case .planning: return "Planning"
        case .checking: return "Checking"
        case .paused: return "Paused"
        case .blocked: return "Blocked · Re-looking"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        case .done: return "Done"
        case .noAction: return "No Action Taken"
        case .unverified: return "Paused · Result unclear"
        case .asking: return "Question for You"
        case .answered: return "Answer"
        }
    }

    /// A task is in flight, so Stop has something to stop.
    var isActive: Bool {
        [.listening, .planning, .checking, .blocked].contains(phase)
    }

    /// Continue is only ever a user action, and only after the agent has let go. A stopped task is over.
    var isResumable: Bool {
        [.paused, .failed, .unverified].contains(phase)
    }

    mutating func apply(_ event: LabEvent) {
        if event.kind == .avatar || event.run < run { return }
        if event.run > run {
            run = event.run
        } else if phase == .paused {
            // Late events from the run the user took over must not wake it up.
            return
        }
        switch event.kind {
        case .avatar: return
        case .speechStarted:
            set(.listening)
        case .instruction:
            set(.planning, event.note.map { "“\($0)”" }, routine: true)
        case .speechEnded, .transcriptFinal, .preparing, .request, .firstDelta:
            set(.planning, phase == .planning ? detail : nil, routine: routineDetail)
        case .command:
            set(.checking, event.verb.map { "Checking \($0) against the live screen" }, routine: true)
            action = event.verb == "type" ? .typing : .working
        case .rejected:
            guard let reason = event.reason else { return set(.planning) }
            if reason.isPause { return set(.paused, reason.userText) }
            set(reason.isStale ? .blocked : .planning, reason.userText)
        case .recovering:
            set(.blocked, event.note)
        case .hearing:
            // Not routine: sound leaves the Mac now, and it takes a while.
            set(.checking, event.note)
        case .posted:
            set(.planning, event.verb.map { "Sent \($0). Looking again" }, routine: true)
            action = event.verb == "type" ? .typing : .working
        case .waitStarted:
            let previous = action
            set(.planning, "Waiting for the screen to settle", routine: true)
            action = previous ?? .working
        case .waitEnded:
            set(.planning)
        case .stopped:
            switch event.reason {
            case .superseded?: return
            case .listeningLost?: set(.failed, Rejection.listeningLost.userText)
            case let reason? where reason.isPause: set(.paused, reason.userText)
            case let reason?: set(.stopped, reason.userText)
            case nil: set(.stopped, event.note)
            }
        case .finished:
            set(.done, event.note)
        case .finishedWithoutAction:
            set(.noAction, event.note)
        case .finishedUnverified:
            set(.unverified, event.note)
        case .asked:
            set(.asking, event.note)
        case .answered:
            set(.answered, event.note)
            anchor = event.point
            figure = event.figure
        case .failed:
            // The note of a failed request names its kind, such as a refused key. It is fixed text, never the server's.
            let kind = event.reason == .modelFailed || event.reason == .stuck ? event.note : nil
            set(.failed, kind ?? event.reason?.userText ?? event.note)
        }
    }

    /// Voice status arrives outside the run numbering. Listening covers a Failed or Stopped card while the microphone
    /// hears something; the card comes back when the listening ends with nothing else in between.
    mutating func voice(listening: Bool) {
        // An open task keeps saying what it does, and can be stopped. The microphone button shows who listens.
        guard !isActive || phase == .listening else { return }
        // What the user has to read or answer stays; Talk shows on its own button.
        guard ![.paused, .asking, .unverified, .noAction, .answered].contains(phase) else { return }
        if listening {
            guard phase != .listening else { return }
            let card = Self.keptCards.contains(phase) ? Card(phase: phase, detail: detail) : nil
            set(.listening)
            covered = card
        } else if phase == .listening {
            let card = covered
            set(card?.phase ?? .ready, card?.detail)
        }
    }

    /// Hands-free is on and hears nothing: a Failed or Stopped card stays or comes back; elsewhere it says Listening.
    mutating func voiceWaiting() {
        voice(listening: covered == nil && !Self.keptCards.contains(phase))
    }

    private static let keptCards: [Phase] = [.failed, .stopped]

    mutating func stoppedByUser() {
        set(.stopped)
    }

    mutating func fail(_ text: String) {
        set(.failed, text)
    }

    private mutating func set(_ phase: Phase, _ detail: String? = nil, routine: Bool = false) {
        routineDetail = routine && detail != nil
        action = nil
        self.phase = phase
        self.detail = detail
        anchor = nil
        figure = []
        covered = nil
    }
}

extension Rejection {
    /// Short, plain reasons for the capsule. Stop reasons are always stated, never shown as success.
    var userText: String {
        switch self {
        case .staleTarget: return "The target changed after the model looked."
        case .windowChanged: return "A different window is now under the target."
        case .focusChanged: return "Keyboard focus moved."
        case .streamStalled: return "The screen feed stalled."
        case .displayChanged: return "The display layout changed."
        case .outOfBounds: return "The target was off screen."
        case .ownWindow: return "A Glance window covers the target. Move or close it, then try again."
        case .secureField: return "Password fields are off limits."
        case .blockedApp: return "This app is off limits."
        case .blockedKey: return "That shortcut is off limits."
        case .invalid: return "The model sent a command Glance could not read."
        case .superseded: return "A newer task replaced this one."
        case .modifierConflict: return "A modifier key is down. Release it before continuing."
        case .inputFailed: return "Glance could not send the input."
        case .partialInput: return "Only part of the text was typed."
        case .unknownTarget: return "Glance could not identify the target."
        case .unavailable: return "This part is not available yet."
        case .modelFailed: return "The model request failed."
        case .maxTurns: return "Used every turn without finishing."
        case .noProgress: return "No progress after several tries."
        case .timeout: return "Timed out."
        case .cancelled: return "Cancelled."
        case .typing: return "Waiting while you type."
        case .speechLost: return "Glance could not make out what you said. Say it again."
        case .noInstruction: return "Glance has no complete instruction, so nothing was done. Say or type it again."
        case .cancelledByUser: return "You asked to stop. Steps already done are kept."
        case .stuck: return "The model could not go on."
        case .takeoverEscape: return "You pressed Esc."
        case .takeoverKey: return "You typed in another app."
        case .takeoverClick: return "You clicked the mouse."
        case .takeoverDrag: return "You dragged the mouse."
        case .takeoverScroll: return "You scrolled."
        case .listeningLost: return "Glance has not seen your mouse or keyboard. Move the mouse or press a key, then send the task again. If that fails, choose End Session, then Start Now."
        }
    }
}
