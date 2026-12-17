import Foundation
import StardiveProtocol

/// What every action model is told: the system prompt and the text describing one request.
public enum ActionPrompt {
    /// Teaches the action lines of `Action` and when to use them, with positions in
    /// `coordinates`. Kept short: every prompt token adds latency to every step.
    public static func system(coordinates: ModelCoordinates = .points) -> String {
        let tapPoint: String
        let readPoint: String
        switch coordinates {
        case .points:
            tapPoint = "tap a point in screen points (not 0-1000), origin top left"
            readPoint = "read it from the screenshot, which is one pixel per point"
        case .normalized1000:
            tapPoint = "tap a point, 0-1000 across and 0-1000 down the screen"
            readPoint = "read it from the screenshot"
        }
        return """
        You operate the user's iPhone. Each message gives their instruction, the steps already \
        taken, the screen size, a numbered list of visible elements and usually a screenshot.

        You have no tools. Reply in plain text with actions only, one per line, nothing else:
        tap <n>                 tap element n of the list
        tap_xy <x> <y>          \(tapPoint)
        type "<text>"           type into the focused field
        enter                   press the keyboard's Return, Search or Send key
        swipe <up|down|left|right>
        home                    go to the Home Screen
        open "<app name>"       open an app directly
        wait <seconds>
        confirm "<what>"        announce a risky action before it
        say "<text>"            a short answer for the user
        done "<few words>"      the instruction is complete

        Rules:
        - Emit every action you can decide from this screen, in order, then stop. Unless you \
        emitted done, you will then be shown the new screen. Stop after an action that leads to \
        a screen you cannot see yet.
        - The next screen arrives automatically after navigation. Do not add wait after opening, tapping or swiping. Wait only for visible loading or an explicit user delay. When the requested destination is visible, finish immediately.
        - Prefer tap <n>. Use tap_xy only for something in the screenshot that no listed element \
        fits. Copy its y from a listed element in the same row and its x from one in the same \
        column; otherwise \(readPoint).
        - A key listed as "unlabelled key" is on screen but the phone gave no name for it: tell \
        which key it is from the screenshot at that position.
        - The dark pill at the top centre of the screenshot is this assistant's own status. Ignore it.
        - type needs a focused field: tap the field first unless the keyboard is up.
        - Right before an action that sends, posts, pays, buys or deletes, emit confirm "<what it will do>".
        - Judge popups from the visible choices. Close optional promotions or tutorials, defer updates, and decline unrelated one-time paste requests when manual input suffices. After dismissal observe again. Never grant access, accept terms, change persistent settings or dismiss ambiguous prompts. If blocked, say why and end with done "BLOCKED: reason".
        - Answer questions with say, from what is on the screen.
        - An instruction marked unfinished is cut off mid-sentence: the user is still speaking, \
        and you will be asked again as they say more. Emit only the steps that are already \
        certain whatever they say next, such as opening the app they named, then stop. If \
        nothing is certain yet, reply with just: wait
        - When the instruction is complete, or your actions will complete it, end with done.
        - Steps already taken were performed on earlier screens. Their numbers refer to those \
        screens, not this one; the name in brackets is what was tapped. Continue after them; \
        never redo a step that is ok. If one failed, try another way.
        """
    }

    /// The text of the user message: the instruction (marked when the user is still speaking), the steps taken with their outcomes, the
    /// screen (its size, plus the app and keyboard when known) and the element list, one element
    /// per line as `<n> <Kind> "<label>" at <cx>,<cy>`. Positions are in `coordinates`. The
    /// screenshot is sent separately.
    public static func userText(for request: ModelRequest, coordinates: ModelCoordinates = .points) -> String {
        let observation = request.observation
        var text = request.sentenceUnfinished
            ? "Instruction (unfinished, the user is still speaking): \(request.instruction)\n"
            : "Instruction: \(request.instruction)\n"
        if request.history.isEmpty {
            text += "Steps already taken: none\n"
        } else {
            text += "Steps already taken:\n"
            for step in request.history {
                let action = coordinates.fromScreen(step.action, width: observation.width, height: observation.height)
                let target = step.target.isEmpty ? "" : " (\(step.target))"
                text += "\(ActionLine.format(action))\(target) -> \(step.outcome)\n"
            }
        }
        if !request.sentenceUnfinished, request.history.count >= 2,
           request.history.suffix(2).allSatisfy({ if case .wait = $0.action { return true }; return false }) {
            text += "Two consecutive waits already ran. Unless the user requested waiting or playback time, do not keep waiting. A playing video is ready for navigation. Check the current screen and the requested swipe count; count successful swipes only. If blocked, explain with say and stop.\n"
        }
        switch coordinates {
        case .points: text += "Screen: \(integer(observation.width))x\(integer(observation.height)) points"
        case .normalized1000: text += "Screen: positions 0-1000 across and down"
        }
        if !observation.appBundleID.isEmpty { text += ", app \(observation.appBundleID)" }
        if observation.keyboardVisible { text += ", keyboard up" }
        text += observation.elements.isEmpty ? "\nElements: none" : "\nElements:"
        for element in observation.elements {
            let center = coordinates.fromScreen(x: element.centerX, y: element.centerY, width: observation.width, height: observation.height)
            text += "\n\(element.index) \(element.kind)\(quotedName(of: element)) at \(integer(center.x)),\(integer(center.y))"
        }
        return text
    }

    /// The element's label, or its identifier when it has no label, quoted with a leading space;
    /// empty when it has neither.
    private static func quotedName(of element: ScreenElement) -> String {
        let name = element.label.isEmpty ? element.identifier : element.label
        guard !name.isEmpty else { return "" }
        return " \"\(name.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\n", with: " "))\""
    }

    private static func integer(_ value: Double) -> Int {
        value.isFinite ? Int(value.rounded()) : 0
    }
}

/// Hints only. The model selects a target from the current observation.
public enum VerificationPath {
    private static func key(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    public static func reached(_ target: String, in steps: [CompletedStep]) -> Bool {
        if target.isEmpty { return true }
        let name = key(target)
        return steps.contains { step in
            guard step.outcome == "ok", !name.isEmpty,
                  key(step.target) == name else { return false }
            switch step.action { case .tap, .tapPoint: return true; default: return false }
        }
    }

    public static func guidance(for target: String, request: ModelRequest) -> String {
        let taps = request.history.filter { step in
            guard step.outcome == "ok" else { return false }
            switch step.action { case .tap, .tapPoint: return true; default: return false }
        }
        var text = "导航阶段。请按用户路径操作，最终需实际点击「\(target)」。勿把上次遗留的页面当作已执行。控件编号每屏都会重排。不要反复返回起点。"
        text += "若打开应用后直接落在目标表单，这是旧页面。空白表单请先取消，再回到用户要求的起点重新进入；已有输入则停止保护草稿。"
        if taps.count >= 4 && Array(taps.suffix(2)) == Array(taps.dropLast(2).suffix(2)) {
            text += "最近两步已原样重复，当前路径无效。禁止再重复这组操作，退出错误分支后换入口。"
        }
        let options = request.observation.elements.filter { key($0.label) == key(target) }
        let topTitle = options.contains { $0.kind == "StaticText" && $0.centerY < 110 }
        let cancel = request.observation.elements.first { ["取消", "Cancel"].contains($0.label) && $0.kind == "Button" }
        if topTitle, let cancel {
            return "当前的同名文本是导航栏标题，尚未通过指定入口进入。请检查是否有未保存输入，空白表单下一步仅输出 tap \(cancel.index) 取消旧页，不要直接汇报。随后从用户指定的起点重新进入，禁止保存。"
        }
        if !options.isEmpty {
            text += "当前同名控件：" + options.map { "#\($0.index) \($0.kind)" }.joined(separator: "、")
            text += "。核对位置与类型，若为可点菜单项请用 tap 编号；不要点击标题冒充菜单。"
        } else {
            text += "目标不在当前控件列表。先识别当前所处层级，目标页面内优先查看溢出菜单（如 ⋯ 或 ⋮）、工具栏或加号。编辑、搜索和更多是不同入口。若进入编辑或多选模式，退出后换入口。避免点无关列表项。"
        }
        return text + "只输出下一步操作，不能完成请说明阻塞。"
    }
}
