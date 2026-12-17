import Foundation
import StardiveProtocol

/// Chooses which elements of the runner's tree a model is shown, and numbers them from 1 in
/// tree order.
///
/// An element is listed when all of these hold:
/// - Its kind is one a user acts on or reads (`listedKinds`). Containers such as Other, Window,
///   Application, Table, NavigationBar and TabBar are not listed; their contents are.
/// - It is not part of the on-screen keyboard. The model types with `type` and submits with
///   `enter`; `Observation.keyboardVisible` says the keyboard is up.
/// - At least 4 points of it are on screen in each direction. The listed frame is clipped to the
///   screen, so the centre a tap aims at is on screen.
/// - It has a label or an identifier (a text input's value counts as its label).
/// - It adds something to the list. An Image inside a listed element is part of that control. A
///   StaticText inside a listed element is dropped when that element's label already says it, in
///   full or as some of its comma-separated parts ("Wi-Fi" inside "Wi-Fi, HomeWiFi"). An element
///   with the same label and visible frame as one already listed is a duplicate.
///
/// Labels carry the state a model needs: a switch reads "Airplane Mode (off)", a text or text
/// field with a value "Edit field (0)". Line breaks in labels become spaces.
enum ElementList {
    static func elements(from nodes: [PageNode], screen: Frame) -> [ScreenElement] {
        var listed: [ScreenElement] = []
        var ancestors: [Ancestor] = []
        for node in nodes {
            while let last = ancestors.last, last.depth >= node.depth { ancestors.removeLast() }
            let inKeyboard = node.kind == "Keyboard" || ancestors.last?.inKeyboard == true
            var entry = Ancestor(depth: node.depth, frame: node.frame, inKeyboard: inKeyboard, listedLabel: nil)
            defer { ancestors.append(entry) }

            guard !inKeyboard, listedKinds.contains(node.kind),
                  let visible = node.frame.intersection(screen),
                  visible.width >= minimumVisibleSide, visible.height >= minimumVisibleSide else { continue }
            let label = displayLabel(node)
            guard !label.isEmpty || !node.identifier.isEmpty else { continue }

            let rawLabel = oneLine(node.label)
            let enclosing = ancestors.filter { $0.listedLabel != nil && $0.frame.contains(node.frame) }
            if node.kind == "Image", !enclosing.isEmpty { continue }
            if node.kind == "StaticText", !rawLabel.isEmpty,
               enclosing.contains(where: { says(rawLabel, within: $0.listedLabel ?? "") }) { continue }
            if listed.contains(where: { $0.label == label && Frame(of: $0) == visible }) { continue }

            listed.append(ScreenElement(index: listed.count + 1, kind: node.kind, label: label,
                                        identifier: node.identifier, x: visible.x, y: visible.y,
                                        width: visible.width, height: visible.height))
            if node.kind == "TextView" {
                listed[listed.count - 1].editorValue = node.value
            }
            entry.listedLabel = rawLabel
        }
        return addingUnlistedKeys(to: listed)
    }

    /// The label of a key the tree left out; see `addingUnlistedKeys(to:)`.
    public static let unlistedKeyLabel = "unlabelled key"

    /// Adds, at the end of the list, the keys of a keypad that the phone's tree left out.
    ///
    /// Some keypads are missing a key in the tree although it is on screen: Calculator's "=" is
    /// one. A model asked to press it then picks a listed neighbour or guesses a point. Keys of
    /// one size sit on a grid, so an empty cell of that grid which no other listed element covers
    /// is almost certainly such a key. It is listed as a Key labelled `unlistedKeyLabel`, for the
    /// model to identify in the screenshot.
    ///
    /// Each key size is its own grid (Calculator has a block of small scientific keys above the
    /// large ones). A grid needs at least five keys in two or more rows and columns, and nothing
    /// is added to one with more than two empty cells: a keypad with that many holes is laid out
    /// that way on purpose.
    static func addingUnlistedKeys(to listed: [ScreenElement]) -> [ScreenElement] {
        let keys = listed.filter { $0.kind == "Key" }
        let grids = Dictionary(grouping: keys) { [$0.width.rounded(), $0.height.rounded()] }
        var result = listed
        for size in grids.keys.sorted(by: { ($0[0], $0[1]) < ($1[0], $1[1]) }) {
            guard let grid = grids[size], grid.count >= 5 else { continue }
            let columns = Set(grid.map { $0.x.rounded() }).sorted()
            let rows = Set(grid.map { $0.y.rounded() }).sorted()
            guard columns.count >= 2, rows.count >= 2 else { continue }

            var empty: [Frame] = []
            for y in rows {
                for x in columns {
                    let centreX = x + size[0] / 2, centreY = y + size[1] / 2
                    let covered = result.contains { element in
                        centreX >= element.x && centreX <= element.x + element.width
                            && centreY >= element.y && centreY <= element.y + element.height
                    }
                    if !covered { empty.append(Frame(x: x, y: y, width: size[0], height: size[1])) }
                }
            }
            guard empty.count <= 2 else { continue }
            for cell in empty {
                result.append(ScreenElement(index: result.count + 1, kind: "Key", label: unlistedKeyLabel,
                                            x: cell.x, y: cell.y, width: cell.width, height: cell.height))
            }
        }
        return result
    }

    /// Element kinds a user can act on or read.
    static let listedKinds: Set<String> = [
        "Button", "Key", "Cell", "Link", "Switch", "Toggle", "CheckBox", "RadioButton",
        "TextField", "SecureTextField", "SearchField", "TextView", "Slider", "Stepper", "PickerWheel",
        "Icon", "MenuItem", "MenuButton", "PopUpButton", "ToolbarButton", "ComboBox", "Tab",
        "DisclosureTriangle", "IncrementArrow", "DecrementArrow", "PageIndicator",
        "StaticText", "Image", "ProgressIndicator", "ActivityIndicator",
        "RatingIndicator", "ValueIndicator", "LevelIndicator",
    ]

    /// Kinds whose value is a state read as on or off: "1" is on, "0" is off.
    private static let onOffKinds: Set<String> = ["Switch", "Toggle", "CheckBox", "RadioButton"]

    /// Kinds whose value is content the model should read: text, a field's contents, a position.
    private static let valueKinds: Set<String> = [
        "StaticText", "TextField", "SecureTextField", "SearchField", "TextView", "Slider", "Stepper",
        "PickerWheel", "PageIndicator", "ProgressIndicator", "RatingIndicator", "ValueIndicator",
        "LevelIndicator",
    ]

    private static let minimumVisibleSide = 4.0

    private struct Ancestor {
        var depth: Int
        var frame: Frame
        var inKeyboard: Bool
        /// The element's label on one line when it was listed; nil when it was not.
        var listedLabel: String?
    }

    /// The label shown to the model, with the value folded in where it carries state or content.
    static func displayLabel(_ node: PageNode) -> String {
        let label = oneLine(node.label)
        let value = oneLine(node.value)
        if onOffKinds.contains(node.kind) {
            guard !label.isEmpty, !value.isEmpty else { return label }
            return "\(label) (\(value == "1" ? "on" : value == "0" ? "off" : value))"
        }
        guard valueKinds.contains(node.kind), !value.isEmpty, value != label else { return label }
        return label.isEmpty ? value : "\(label) (\(value))"
    }

    /// Whether `text` is all of `label` or a run of its comma-separated parts.
    private static func says(_ text: String, within label: String) -> Bool {
        text == label || label.hasPrefix(text + ", ") || label.hasSuffix(", " + text)
            || label.contains(", " + text + ", ")
    }

    private static func oneLine(_ text: String) -> String {
        guard text.contains(where: \.isNewline) else { return text }
        return text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

private extension Frame {
    init(of element: ScreenElement) {
        self.init(x: element.x, y: element.y, width: element.width, height: element.height)
    }
}
