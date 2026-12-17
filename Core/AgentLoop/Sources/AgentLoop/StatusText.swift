import Foundation
import StardiveProtocol

/// Why a task ended without finishing. The text is short and fit to show the user.
enum TaskFailure: Error, Equatable {
    case model(String)
    case phone(String)
    case limit(String)
    case blocked(String)

    var label: String {
        switch self {
        case .model: "Model Error"
        case .phone: "Phone Error"
        case .limit: "Step Limit"
        case .blocked: "任务受阻"
        }
    }

    var detail: String {
        switch self {
        case .model(let text), .phone(let text), .limit(let text), .blocked(let text): text
        }
    }

    /// One bounded line saying what a phone or model implementation reported.
    static func describe(_ error: any Error) -> String {
        let text = (error as? LocalizedError)?.errorDescription
            ?? (error as? URLError)?.localizedDescription
            ?? String(describing: error)
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "Unknown error"
        return line.count > 120 ? line.prefix(119) + "\u{2026}" : line
    }
}

extension Action {
    /// One or two words for the Dynamic Island while this action runs.
    var statusLabel: String {
        switch self {
        case .tap, .tapPoint: "Tapping"
        case .type: "Typing"
        case .enter: "Entering"
        case .swipe: "Scrolling"
        case .home: "Going Home"
        case .open(let app): "Opening \(app)"
        case .wait: "Waiting"
        case .confirm: "Confirming"
        case .say: "Answering"
        case .done: "Done"
        }
    }
}

extension AgentStatus {
    static let listening = AgentStatus(phase: .listening, label: "Listening")

    static func thinking(about heard: String) -> AgentStatus {
        AgentStatus(phase: .thinking, label: "Thinking", detail: heard)
    }

    /// `detail` is the utterance being worked on, or the text of a `say`.
    static func acting(_ action: Action, detail: String) -> AgentStatus {
        AgentStatus(phase: .acting, label: action.statusLabel, detail: detail)
    }

    static func confirming(_ what: String, secondsLeft: Int) -> AgentStatus {
        AgentStatus(phase: .confirming, label: "Confirming", detail: what, countdown: Double(secondsLeft))
    }

    static func done(_ detail: String) -> AgentStatus {
        AgentStatus(phase: .done, label: "Done", detail: detail)
    }

    /// The user halted the task: "Stopped" or "Cancelled".
    static func halted(_ label: String, detail: String) -> AgentStatus {
        AgentStatus(phase: .done, label: label, detail: detail)
    }

    static func failed(_ failure: TaskFailure) -> AgentStatus {
        AgentStatus(phase: .error, label: failure.label, detail: failure.detail)
    }
}
