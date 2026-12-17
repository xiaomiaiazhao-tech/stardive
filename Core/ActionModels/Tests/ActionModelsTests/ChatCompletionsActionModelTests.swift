import XCTest
import StardiveProtocol
@testable import ActionModels

final class ChatCompletionsActionModelTests: XCTestCase {
    private let key = "sk-test-0123456789abcdef"

    private func model(coordinates: ModelCoordinates = .points, sendsScreenshot: Bool = true, extraBody: [String: JSONValue] = [:]) -> ChatCompletionsActionModel {
        ChatCompletionsActionModel(.init(
            endpoint: URL(string: "https://example.test/v1/chat/completions")!,
            apiKey: key,
            model: "test-model",
            name: "test",
            extraBody: extraBody,
            timeout: 12,
            sendsScreenshot: sendsScreenshot,
            coordinates: coordinates
        ), session: StubURLProtocol.session())
    }

    private let screen = Observation(
        jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        width: 440,
        height: 956,
        elements: [
            ScreenElement(index: 1, kind: "Key", label: "7", identifier: "Seven", x: 16, y: 678, width: 96, height: 48),
            ScreenElement(index: 2, kind: "Button", label: "", identifier: "SidebarButton", x: 24, y: 66, width: 36, height: 36),
            ScreenElement(index: 3, kind: "Cell", label: "Say \"hi\"\nnow", x: 0, y: 100, width: 440, height: 50),
            ScreenElement(index: 4, kind: "Other", label: "", x: 0, y: 0, width: 10, height: 10),
        ],
        appBundleID: "com.apple.calculator",
        keyboardVisible: true
    )

    private func body(of request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    // MARK: - Request

    func testRequestShape() throws {
        let request = try model(extraBody: ["max_tokens": 2000, "stream_options": ["include_usage": true], "stream": false])
            .makeURLRequest(for: ModelRequest(instruction: "Work out 7 times 8", observation: screen))
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://example.test/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
        XCTAssertEqual(request.timeoutInterval, 12)

        let body = try body(of: request)
        XCTAssertEqual(body["model"] as? String, "test-model")
        XCTAssertEqual(body["stream"] as? Bool, false, "an extra key replaces the default")
        XCTAssertEqual(body["max_tokens"] as? Int, 2000)
        XCTAssertEqual((body["stream_options"] as? [String: Any])?["include_usage"] as? Bool, true)

        let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[0]["content"] as? String, ActionPrompt.system())
        XCTAssertEqual(messages[1]["role"] as? String, "user")
        let parts = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        XCTAssertEqual(parts[0]["type"] as? String, "text")
        XCTAssertEqual(parts[0]["text"] as? String, ActionPrompt.userText(for: ModelRequest(instruction: "Work out 7 times 8", observation: screen)))
        XCTAssertEqual(parts[1]["type"] as? String, "image_url")
        XCTAssertEqual((parts[1]["image_url"] as? [String: Any])?["url"] as? String, "data:image/jpeg;base64,/9j/2Q==")
    }

    func testWithoutScreenshotTheUserContentIsText() throws {
        let request = ModelRequest(instruction: "Go home", observation: screen)
        let screenshotOff = try XCTUnwrap(body(of: model(sendsScreenshot: false).makeURLRequest(for: request))["messages"] as? [[String: Any]])
        XCTAssertEqual(screenshotOff[1]["content"] as? String, ActionPrompt.userText(for: request))

        var noImage = request
        noImage.observation.jpeg = nil
        let imageMissing = try XCTUnwrap(body(of: model().makeURLRequest(for: noImage))["messages"] as? [[String: Any]])
        XCTAssertEqual(imageMissing[1]["content"] as? String, ActionPrompt.userText(for: noImage))
    }

    func testUserText() {
        let request = ModelRequest(instruction: "Work out 7 times 8\nno, 7 times 9", observation: screen, history: [
            CompletedStep(action: .tap(element: 37), target: "7"),
            CompletedStep(action: .tap(element: 40)),
            CompletedStep(action: .tapPoint(x: 376, y: 870), target: "unlabelled key", outcome: "the screen did not change"),
        ])
        XCTAssertEqual(ActionPrompt.userText(for: request), """
        Instruction: Work out 7 times 8
        no, 7 times 9
        Steps already taken:
        tap 37 (7) -> ok
        tap 40 -> ok
        tap_xy 376 870 (unlabelled key) -> the screen did not change
        Screen: 440x956 points, app com.apple.calculator, keyboard up
        Elements:
        1 Key "7" at 64,702
        2 Button "SidebarButton" at 42,84
        3 Cell "Say \\"hi\\" now" at 220,125
        4 Other at 5,5
        """)
    }

    func testUserTextWithoutHistoryOrElements() {
        let request = ModelRequest(instruction: "Go home", observation: Observation(jpeg: nil, width: 440, height: 956, elements: []))
        XCTAssertEqual(ActionPrompt.userText(for: request), """
        Instruction: Go home
        Steps already taken: none
        Screen: 440x956 points
        Elements: none
        """)
    }

    func testNormalizedCoordinatesInThePrompt() {
        let request = ModelRequest(instruction: "Work out 7 times 8", observation: screen, history: [
            CompletedStep(action: .tapPoint(x: 376, y: 870)),
        ])
        let text = ActionPrompt.userText(for: request, coordinates: .normalized1000)
        XCTAssertTrue(text.contains("tap_xy 855 910 -> ok"), text)
        XCTAssertTrue(text.contains("Screen: positions 0-1000 across and down, app com.apple.calculator"), text)
        XCTAssertTrue(text.contains(#"1 Key "7" at 145,734"#), text)
        XCTAssertTrue(ActionPrompt.system(coordinates: .normalized1000).contains("tap_xy <x> <y>          tap a point, 0-1000 across and 0-1000 down the screen"))
        XCTAssertTrue(ActionPrompt.system().contains("tap a point in screen points (not 0-1000)"))
    }

    func testCalculatorFixtureNumbering() throws {
        let text = ActionPrompt.userText(for: ModelRequest(instruction: "Work out 7 times 8", observation: try FixtureScreens.calculator()))
        XCTAssertTrue(text.contains(#"37 Key "7" at 64,702"#), text)
        XCTAssertTrue(text.contains(#"38 Key "8" at 168,702"#), text)
        XCTAssertTrue(text.contains(#"40 Key "Multiply" at 376,702"#), text)
        XCTAssertTrue(text.contains(#"51 Key "Point" at 272,870"#), text)
        XCTAssertFalse(text.contains("Equals"), "the equals key is missing from the fixture's element list")
    }

    func testDescriptionsNeverShowTheKey() {
        let configuration = model().configuration
        var dumped = ""
        dump(configuration, to: &dumped)
        for text in [String(describing: configuration), String(reflecting: configuration), "\(configuration)", dumped] {
            XCTAssertFalse(text.contains("0123456789"), text)
            XCTAssertTrue(text.contains("test-model"), text)
        }
    }

    // MARK: - Response

    func testStreamsActionsAndConvertsNormalizedPoints() async throws {
        StubURLProtocol.script(.init(chunks: [
            RecordedStreamTests.stream([#"{"choices":[{"delta":{"content":"tap 1\ntap_xy 855 "}}]}"#]),
            RecordedStreamTests.stream([#"{"choices":[{"delta":{"content":"910\n"},"finish_reason":"stop"}]}"#, "[DONE]"]),
        ]))
        var events: [ModelEvent] = []
        for try await event in model(coordinates: .normalized1000).actions(for: ModelRequest(instruction: "x", observation: screen)) {
            events.append(event)
        }
        XCTAssertEqual(RecordedStreamTests.actions(in: events), [.tap(element: 1), .tapPoint(x: 376, y: 870)])
        XCTAssertNotNil(RecordedStreamTests.timing(in: events))
    }

    func testRateLimitCarriesRetryAfterAndMessage() async {
        StubURLProtocol.script(.init(status: 429, headers: ["Retry-After": "7"], chunks: [
            Data(#"{"message":"Requests per minute limit exceeded","type":"too_many_requests_error"}"#.utf8),
        ]))
        let error = await failure(of: model())
        XCTAssertEqual(error as? ActionModelError, .rateLimited(retryAfter: 7, message: "Requests per minute limit exceeded"))
        XCTAssertEqual((error as? ActionModelError)?.status, 429)
    }

    func testHTTPErrorsCarryStatusAndServerMessage() async {
        StubURLProtocol.script(.init(status: 400, chunks: [Data(#"{"error":{"message":"bad field","type":"invalid_request_error"}}"#.utf8)]))
        let badRequest = await failure(of: model())
        XCTAssertEqual(badRequest as? ActionModelError, .http(status: 400, message: "bad field"))

        StubURLProtocol.script(.init(status: 502, chunks: [Data("upstream exploded\n".utf8)]))
        let gateway = await failure(of: model())
        XCTAssertEqual(gateway as? ActionModelError, .http(status: 502, message: "upstream exploded"))

        StubURLProtocol.script(.init(status: 503))
        let unavailable = await failure(of: model())
        XCTAssertEqual(unavailable as? ActionModelError, .http(status: 503, message: "service unavailable"))
    }

    func testServerEchoOfTheKeyIsRedacted() async {
        StubURLProtocol.script(.init(status: 401, chunks: [
            Data(#"{"error":{"message":"Incorrect API key provided: sk-test-****cdef. Full: sk-test-0123456789abcdef"}}"#.utf8),
        ]))
        let error = await failure(of: model())
        XCTAssertEqual(error as? ActionModelError, .http(status: 401, message: "Incorrect API key provided: [key]****[key]. Full: [key]"))
    }

    func testTimeoutAndNetworkFailures() async {
        StubURLProtocol.script(.init(error: URLError(.timedOut)))
        let timeout = await failure(of: model())
        XCTAssertEqual(timeout as? ActionModelError, .timedOut(seconds: 12))

        StubURLProtocol.script(.init(error: URLError(.notConnectedToInternet)))
        let offline = await failure(of: model())
        guard case .network = offline as? ActionModelError else { return XCTFail("expected a network error, got \(String(describing: offline))") }
    }

    func testCancellingTheConsumerCancelsTheRequest() async throws {
        let stopped = expectation(description: "request stopped")
        StubURLProtocol.script(.init(
            chunks: [RecordedStreamTests.stream([#"{"choices":[{"delta":{"content":"tap 1\n"}}]}"#])],
            finishes: false
        ), onStop: { stopped.fulfill() })
        let firstAction = expectation(description: "first action")
        let model = model()
        let consumer = Task {
            for try await event in model.actions(for: ModelRequest(instruction: "x", observation: screen)) {
                if case .action = event { firstAction.fulfill() }
            }
        }
        await fulfillment(of: [firstAction], timeout: 5)
        consumer.cancel()
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testModelCoordinatesConversion() {
        let normalized = ModelCoordinates.normalized1000
        XCTAssertEqual(normalized.toScreen(.tapPoint(x: 855, y: 910), width: 440, height: 956), .tapPoint(x: 376, y: 870))
        XCTAssertEqual(normalized.fromScreen(.tapPoint(x: 376, y: 870), width: 440, height: 956), .tapPoint(x: 855, y: 910))
        XCTAssertEqual(normalized.toScreen(.tap(element: 3), width: 440, height: 956), .tap(element: 3))
        XCTAssertEqual(ModelCoordinates.points.toScreen(.tapPoint(x: 855, y: 910), width: 440, height: 956), .tapPoint(x: 855, y: 910))
    }

    private func failure(of model: ChatCompletionsActionModel) async -> Error? {
        do {
            for try await _ in model.actions(for: ModelRequest(instruction: "x", observation: screen)) {}
            return nil
        } catch {
            return error
        }
    }
}
