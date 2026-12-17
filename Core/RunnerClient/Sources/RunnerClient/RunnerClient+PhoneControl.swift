import Foundation
import StardiveProtocol

extension RunnerClient: PhoneControl {
    /// Reads the screen: the visible element tree (`page_source{visible_only: true}`) and, when
    /// `includeImage` is true, a JPEG at one pixel per point fetched at the same time. Elements are
    /// chosen, labelled and numbered as `ElementList` describes. `capturedAt` is when the requests
    /// were sent.
    public func observe(includeImage: Bool) async throws -> Observation {
        do {
            return try await observeOnce(includeImage: includeImage)
        } catch let error as RunnerError {
            guard case let .rpc(code, message) = error, code == -32000,
                  message.hasPrefix("page_source exceeded ") else { throw error }
            // A timeout doesn't cancel the runner's UI work. Never replay gestures.
            // Only acquire a fresh tree/image pair after the old read actually finished.
            for delay in [0, 350, 750, 1400] {
                try Task.checkCancellation()
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                guard let log = try? await call("logs", ["text": "page_source", "max_elements": 12], timeout: 2),
                      let lines = log["lines"]?.arrayValue else { throw error }
                if Self.readCompleted(lines.compactMap { $0.stringValue }) {
                    try Task.checkCancellation()
                    return try await observeOnce(includeImage: includeImage)
                }
            }
            throw error
        }
    }

    static func readCompleted(_ lines: [String]) -> Bool {
        guard let timeout = lines.lastIndex(where: { $0.contains("⏱ TIMEOUT page_source ") }) else { return false }
        let tail = lines.suffix(from: timeout + 1)
        guard !tail.contains(where: { $0.contains("→ page_source") }) else { return false }
        return tail.contains { $0.contains("⏱ ✓ page_source ") }
    }

    private func observeOnce(includeImage: Bool) async throws -> Observation {
        let sentAt = Date()
        async let page = call("page_source", ["visible_only": true])
        let jpeg = includeImage ? try await screenshot() : nil
        let tree = try await page
        guard let source = tree["source"]?.stringValue else {
            throw RunnerError.invalidResponse("page_source returned no tree text")
        }
        let nodes = PageSource.parse(source)
        let screen = try await screen(root: nodes.first { $0.kind == "Application" })
        return Observation(
            jpeg: jpeg, width: screen.width, height: screen.height,
            elements: ElementList.elements(from: nodes, screen: screen),
            appBundleID: tree["bundle_id"]?.stringValue ?? "",
            keyboardVisible: tree["keyboard"]?["visible"]?.boolValue ?? nodes.contains { $0.kind == "Keyboard" },
            capturedAt: sentAt)
    }

    /// Sends one action and returns as soon as the runner has performed it. Every gesture passes
    /// `settle: false`: the agent loop decides when the screen has settled.
    ///
    /// - `tap(element:)` taps the centre of that element's listed (on-screen) frame in `observation`.
    /// - `enter` sends the focused field's Return, Search or Send key through `type`'s `submit`.
    /// - `swipe` up and down page through content, as the runner advises (`page`, a precise
    ///   screenful with no momentum); up means the finger moves up, so it reveals what is below.
    ///   Left and right swipe across the middle of the screen, over 60% of its width.
    /// - `open(app:)` resolves the name to a bundle id with `resolve_app`, preferring a result
    ///   whose name matches exactly, and launches it; when nothing resolves, the name itself is
    ///   launched as a bundle id. A locked phone opens no app: then this throws `phoneLocked`.
    /// - `wait` sleeps here without calling the runner, for at most a day; NaN or a negative number
    ///   of seconds returns at once.
    ///
    /// - Throws: `RunnerError.unknownElement` for a number `observation` does not list,
    ///   `RunnerError.phoneLocked` for `open` on a locked phone, and `RunnerError.notAPhoneAction`
    ///   for `confirm`, `say` and `done`.
    public func perform(_ action: Action, decidedFrom observation: Observation) async throws {
        switch action {
        case .tap, .tapPoint:
            try await tap([try point(of: action, in: observation)])
        case .type(let text):
            _ = try await call("type", ["text": .string(text), "settle": false])
        case .enter:
            _ = try await call("type", ["text": "", "submit": true, "settle": false])
        case .swipe(let direction):
            try await swipe(direction, width: observation.width, height: observation.height)
        case .home:
            _ = try await call("home")
        case .open(let app):
            try await launch(bundleID(forApp: app) ?? app)
        case .wait(let seconds):
            try await Task.sleep(nanoseconds: Self.nanoseconds(waiting: seconds))
        case .confirm:
            throw RunnerError.notAPhoneAction("confirm")
        case .say:
            throw RunnerError.notAPhoneAction("say")
        case .done:
            throw RunnerError.notAPhoneAction("done")
        }
    }

    /// How long `wait` sleeps for `seconds` a model asked for: nothing for NaN or a negative number,
    /// and at most a day, so any value (`wait inf` included) converts to nanoseconds without trapping.
    static func nanoseconds(waiting seconds: Double) -> UInt64 {
        guard seconds > 0 else { return 0 }
        return UInt64(min(seconds, 86_400) * 1_000_000_000)
    }

    public func screenshot() async throws -> Data {
        let shot = try await call("screenshot", ["format": "jpeg", "scale": 1, "quality": 0.5])
        guard let encoded = shot["data"]?.stringValue, let jpeg = Data(base64Encoded: encoded) else {
            throw RunnerError.invalidResponse("screenshot returned no base64 image data")
        }
        return jpeg
    }

    /// Sends all the taps in one `tap_points` call, in order.
    ///
    /// - Throws: `RunnerError.unknownElement` for a number `observation` does not list and
    ///   `RunnerError.notAPhoneAction` for anything that is not a tap, before any tap is sent.
    public func perform(taps: [Action], decidedFrom observation: Observation) async throws {
        try await tap(try taps.map { try point(of: $0, in: observation) })
    }

    /// Where a tap lands: the centre of the element's listed (on-screen) frame, or the point given.
    private func point(of action: Action, in observation: Observation) throws -> (x: Double, y: Double) {
        switch action {
        case .tap(let index):
            guard let element = observation.element(index) else {
                throw RunnerError.unknownElement(index, listed: observation.elements.count)
            }
            return (element.centerX, element.centerY)
        case .tapPoint(let x, let y):
            return (x, y)
        default:
            throw RunnerError.notAPhoneAction("\(action) among taps")
        }
    }

    /// Taps the points in order. `tap_points` is Stardive's addition to the runner: bare touches
    /// in one request, with none of the screen reads its `tap` makes around every touch (what is
    /// under the point, system alerts, the app in front), which cost more than the touch. This
    /// client reads the screen itself before and after. A runner without it gets `tap` calls.
    private func tap(_ points: [(x: Double, y: Double)]) async throws {
        guard !points.isEmpty else { return }
        if !lacksTapPoints {
            do {
                _ = try await call("tap_points", ["points": .array(points.map { .array([.number($0.x), .number($0.y)]) })])
                return
            } catch RunnerError.rpc(code: Self.methodNotFound, message: _) {
                lacksTapPoints = true
            }
        }
        for point in points {
            _ = try await call("tap", ["x": .number(point.x), "y": .number(point.y), "settle": false])
        }
    }

    /// JSON-RPC's code for a method the server does not have.
    private static let methodNotFound = -32601

    private func swipe(_ direction: SwipeDirection, width: Double, height: Double) async throws {
        switch direction {
        case .up:
            _ = try await call("page", ["direction": "down", "settle": false])
        case .down:
            _ = try await call("page", ["direction": "up", "settle": false])
        case .left, .right:
            let startX = direction == .left ? width * 0.8 : width * 0.2
            _ = try await call("swipe", ["direction": .string(direction.rawValue), "x": .number(startX),
                                         "y": .number(height / 2), "distance": .number(width * 0.6),
                                         "settle": false])
        }
    }

    /// Opens the app. The runner reports a refused open as a wrong or missing bundle id, which is
    /// also what it says on a locked phone; so after a refusal this asks `is_locked`, and throws
    /// `phoneLocked` when it is. Any other failure, or a failed check, is passed on as it came.
    private func launch(_ bundleID: String, timeout: TimeInterval = 30) async throws {
        do {
            _ = try await call("launch_app", ["bundle_id": .string(bundleID)], timeout: timeout)
        } catch let refusal as RunnerError {
            guard case .rpc = refusal else { throw refusal }
            guard (try? await call("is_locked"))?["locked"]?.boolValue == true else { throw refusal }
            throw RunnerError.phoneLocked
        }
    }

    /// The bundle id `resolve_app` finds for an app name, or nil when the lookup finds nothing or
    /// fails on the phone (for example an App Store search that timed out).
    private func bundleID(forApp name: String) async throws -> String? {
        if name.range(of: #"^[A-Za-z][A-Za-z0-9-]*(?:\.[A-Za-z0-9-]+){2,}$"#, options: .regularExpression) != nil { return name }
        let resolved: [String: JSONValue]
        do {
            resolved = try await call("resolve_app", ["text": .string(name)])
        } catch RunnerError.rpc {
            return nil
        }
        let apps = resolved["apps"]?.arrayValue ?? []
        let exact = apps.first { $0["name"]?.stringValue?.caseInsensitiveCompare(name) == .orderedSame }
        guard let bundleID = (exact ?? apps.first)?["bundle_id"]?.stringValue, !bundleID.isEmpty else { return nil }
        return bundleID
    }
}

/// Only the opening clause can name the app. Never use an in-app route.
public struct LaunchTarget: Sendable {
    public let name: String

    public init?(_ instruction: String) {
        guard let match = instruction.range(of: #"^\s*(?:请|帮我|请帮我)?(?:打开|启动|进入|open\s+)"#, options: [.caseInsensitive, .regularExpression]) else { return nil }
        let clause = instruction[match.upperBound...].prefix { !"，,。；;、：:！!？?\n".contains($0) }
        var app = clause.trimmingCharacters(in: .whitespaces)
        if let end = app.range(of: #"(?:然后|并进入|并查看|并点击|并搜索|查看|点击|\s+-\s+|→)"#, options: .regularExpression) {
            app = String(app[..<end.lowerBound])
        }
        app = app.replacingOccurrences(of: #"(?i)(?<=\p{Han})\s*app(?=\s|$|daily|beta|dev)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !app.isEmpty, app.count <= 48, !app.contains("/") else { return nil }
        name = app
    }

    func exactID(_ entries: [JSONValue]) -> String? {
        func key(_ s: String) -> String { s.lowercased().filter { !$0.isWhitespace } }
        let ids = Set(entries.compactMap { item -> String? in
            guard let id = item["bundle_id"]?.stringValue, !id.isEmpty,
                  key(item["name"]?.stringValue ?? "") == key(name) || id == name else { return nil }
            return id
        })
        return ids.count == 1 ? ids.first : nil
    }
}

extension RunnerClient {
    /// Resolve against local names only. Partial hits must not launch a different edition.
    public func openInstalled(_ target: LaunchTarget, launchTimeout: TimeInterval = 6) async throws -> String? {
        let result: [String: JSONValue]
        do {
            result = try await call("list_apps", timeout: 3)
        } catch RunnerError.rpc { return nil }
          catch RunnerError.timeout { return nil }
        guard let id = target.exactID(result["apps"]?.arrayValue ?? []) else { return nil }
        try Task.checkCancellation()
        do {
            try await launch(id, timeout: launchTimeout)
        } catch RunnerError.timeout {
            // The launch may have completed. Check foreground before suggesting search.
        } catch RunnerError.rpc {
            return nil
        }
        for delay in [0, 250, 500] {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            do {
                let info = try await call("page_source", ["visible_only": true, "max_depth": 1], timeout: 4)
                if info["bundle_id"]?.stringValue == id { return id }
            } catch RunnerError.timeout { return nil }
              catch RunnerError.rpc { return nil }
        }
        return nil
    }
}
