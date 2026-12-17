import Foundation

/// Persist only the goal ledger. Do not restore stale UI selectors or coordinates.
public struct PlanProgress: Sendable, Codable, Equatable {
    public let goals: [String]
    public let results: [String]
    public let activity: String
    public let attempts: Int
    var recent: [String]? = nil
    public var titles: [String] {
        goals.map { raw in
            if let item = Lookup(raw) { return "查询 " + item.query }
            return (raw.hasPrefix("S:") || raw.hasPrefix("U:") || raw.hasPrefix("W:") || raw.hasPrefix("R:")) ? String(raw.dropFirst(2)) : raw
        }
    }
    public var next: String? { titles.dropFirst(results.count).first }
    public var canResumeFromSource: Bool {
        guard results.count < goals.count else { return false }
        return Lookup(goals[results.count]) != nil && goals.prefix(results.count).allSatisfy { Lookup($0) != nil }
    }
    public var completed: Bool { !goals.isEmpty && goals.count == results.count }
}
