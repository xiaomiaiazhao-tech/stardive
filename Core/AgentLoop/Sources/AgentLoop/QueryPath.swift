import Foundation
import StardiveProtocol

/// The planner supplies data, never screen positions or executable operations.
struct Lookup: Equatable, Sendable {
    let subject: String
    let query: String

    init?(_ text: String) {
        let fields = text.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
        guard fields.count == 3, fields[0] == "Q", !fields[1].isEmpty,
              fields[2].contains(fields[1]), fields[2].count <= 100,
              !text.contains(where: { $0.isNewline }) else { return nil }
        subject = fields[1]
        query = fields[2]
    }
}

/// A session-local path stores control semantics, never old indices or coordinates.
struct QueryPath: Sendable {
    struct Selector: Sendable {
        let app: String
        let kind: String
        let name: String
        init(_ screen: Observation, _ field: ScreenElement) {
            app = screen.appBundleID
            kind = field.kind
            name = QueryPath.name(field)
        }
        func matches(_ screen: Observation, _ field: ScreenElement) -> Bool {
            app == screen.appBundleID && kind == field.kind && name == QueryPath.name(field)
        }
    }
    private var verified: Selector?
    static func name(_ field: ScreenElement) -> String {
        String(field.label.prefix { $0 != "(" && $0 != "（" }).trimmingCharacters(in: .whitespaces).lowercased()
    }
    static func searchLike(_ item: ScreenElement) -> Bool {
        item.kind == "SearchField" || (["TextField","StaticText","Button"].contains(item.kind)
            && ["搜索","搜尋","search"].contains(where: { name(item).contains($0) }))
    }
    static func field(_ screen: Observation) -> ScreenElement? {
        let candidates = screen.elements.filter {
            searchLike($0) && $0.kind != "Button" && $0.centerY < screen.height * 0.35
        }
        let inputs = candidates.filter(\.isTextInput)
        if inputs.count == 1 { return inputs.first }
        return candidates.count == 1 ? candidates.first : nil
    }
    static func clear(_ screen: Observation, field: ScreenElement) -> ScreenElement? {
        screen.elements.first {
            $0.kind == "Button" && ["清除文本","清除文字","Clear text"].contains($0.label)
            && abs($0.centerY - field.centerY) < max(16, field.height / 2)
        }
    }
    static func blocked(_ screen: Observation) -> Bool {
        screen.elements.contains { ["Alert","Sheet","SecureTextField"].contains($0.kind) ||
            ["允许粘贴","不允许粘贴","Allow Paste","Don’t Allow Paste"].contains($0.label) }
    }
    func resolve(_ screen: Observation) -> ScreenElement? {
        guard !Self.blocked(screen), !screen.appBundleID.isEmpty else { return nil }
        if let verified {
            let matches = screen.elements.filter { verified.matches(screen, $0) && $0.centerY < screen.height * 0.35 }
            if matches.count == 1 { return matches.first }
        }
        return Self.field(screen)
    }
    mutating func learn(_ screen: Observation) {
        if let field = Self.field(screen) { verified = Selector(screen, field) }
    }
    func canReuse(_ screen: Observation) -> Bool {
        guard let verified, let item = resolve(screen) else { return false }
        return verified.matches(screen, item)
    }
    static func ready(_ screen: Observation, for item: Lookup) -> Bool {
        guard !screen.keyboardVisible, !blocked(screen),
              !screen.elements.contains(where: { $0.kind == "ActivityIndicator" }),
              screen.elements.count > 9, let field = field(screen) else { return false }
        return field.label.contains(item.subject)
    }
}
