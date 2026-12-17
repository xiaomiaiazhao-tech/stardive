import XCTest
import StardiveProtocol
@testable import AgentLoop

final class TaskPlanTests: XCTestCase {
    func testResumeKeepsFactsAndDoesNotReplayEarlierGoals() throws {
        let screen = Screens.screen(app: "catalog", [])
        var p = TaskPlan()
        _ = try p.evaluate(.say(text: "PLAN|Q:A:A price|Q:B:B price|S:compare"), on: screen, touched: false)
        try p.finishLookup("A 10", screen: screen)
        var resumed = TaskPlan(resume: p.snapshot("paused"))
        XCTAssertEqual(resumed.lookup?.subject, "B")
        XCTAssertThrowsError(try resumed.finishLookup("A 10", screen: screen))
        try resumed.finishLookup("B 20", screen: screen)
        XCTAssertTrue(resumed.isFinalSummary)
        XCTAssertEqual(resumed.verifiedFacts, "A 10\nB 20")
    }

    func testSearchRecoveryLimitedToOneRestartAndSafeScreens() throws {
        var p = TaskPlan()
        let screen = Screens.screen(app: "reader", [])
        _ = try p.evaluate(.say(text: "PLAN|Q:A:A rate|Q:B:B rate|S:compose|W:save"), on: screen, touched: false)
        try p.finishLookup("A 12", screen: screen)
        XCTAssertTrue(p.snapshot("paused").canResumeFromSource)
        XCTAssertFalse(p.claimRestart(editor("")))
        XCTAssertFalse(p.claimRestart(Screens.screen(app: "reader", Screens.column([("Alert","Permission","")]))))
        XCTAssertTrue(p.claimRestart(screen))
        XCTAssertFalse(p.claimRestart(screen))
        XCTAssertEqual(p.verifiedFacts, "A 12")
        XCTAssertEqual(p.lookup?.subject, "B")
        p.performed(.tap(element: 1), on: screen)
        try p.finishLookup("B 20", screen: screen)
        XCTAssertFalse(p.snapshot("paused").canResumeFromSource)
    }

    func testMissingSearchControlRetriesThenRestartsOnce() async {
        let restarts = Log<String>()
        let progress = Log<String>()
        let h = Harness(screen: Screens.screen(app: "catalog", [])) {
            $0.planned = true
            $0.restartSearchApp = { bundle in restarts.append(bundle); return true }
            $0.planChanged = { snapshot in progress.append(snapshot.activity) }
        }
        h.model.reply(.say(text: "PLAN|Q:book:book price|S:compare"))
        h.model.reply(.say(text: "RETRY"))
        h.model.reply(.say(text: "RESTART"))
        await h.say("search book")
        await h.backToListening()
        XCTAssertEqual(restarts.values, ["catalog"])
        XCTAssertEqual(progress.values.filter { $0.contains("判断恢复方式") }.count, 2)
        XCTAssertTrue(h.phone.performed.values.isEmpty)
    }

    func testAgentCanStopWithoutRestarting() async {
        let h = Harness(screen: Screens.screen(app: "catalog", [])) {
            $0.planned = true
            $0.restartSearchApp = { _ in XCTFail("unexpected restart"); return false }
        }
        h.model.reply(.say(text: "PLAN|Q:book:book price|S:compare"))
        h.model.reply(.say(text: "STOP|draft in progress"))
        await h.say("search book")
        await h.backToListening()
        XCTAssertTrue(h.phone.performed.values.isEmpty)
        XCTAssertEqual(h.model.requests.count, 2)
    }

    func testEvidenceAlreadyOnScreenRequiresNoGestures() async {
        let h = Harness(screen: editor("report")) { $0.planned = true }
        h.model.reply(.say(text: "PLAN|R:check report"))
        h.model.reply(.say(text: "PASS|report visible"))
        await h.say("check report")
        await h.backToListening()
        XCTAssertEqual(h.phone.performed.values, [])
        XCTAssertTrue(h.statusLines.contains("done Done|report visible"))
    }

    func testComparisonUsesPreviousPagesWithoutRepeatingSearch() async {
        let h = Harness(screen: Screens.screen(app: "catalog", [])) {
            $0.planned = true
            $0.resumePlan = PlanProgress(goals: ["Q:A:A rate","Q:B:B rate","Q:C:C rate","R:compare","S:compose"],
                                         results: ["A 10","B 5","C 20"], activity: "paused", attempts: 0)
        }
        h.model.reply(.say(text: "PASS|B lowest"))
        h.model.reply(.say(text: "Choose B"))
        await h.say("compare rates")
        await h.backToListening()
        let prompts = h.model.requests.values.map(\.instruction)
        XCTAssertEqual(prompts.count, 2)
        for fact in ["A 10", "B 5", "C 20"] {
            XCTAssertTrue(prompts.first?.contains(fact) == true)
        }
        XCTAssertEqual(h.phone.performed.values, [])
        XCTAssertTrue(h.statusLines.contains { $0.contains("done Done|Choose B") })
    }

    func testReadRetryCanFinishWithoutTouchButCannotConfirmWrite() async {
        let h = Harness(screen: editor("report")) { $0.planned = true }
        h.model.reply(.say(text: "PLAN|R:check report"))
        h.model.reply(.say(text: "RETRY|check title"))
        h.model.reply(.say(text: "CHECK|1|title visible"))
        h.model.reply(.say(text: "PASS|report visible"))
        await h.say("check report")
        await h.backToListening()
        XCTAssertEqual(h.phone.performed.values, [])
        XCTAssertTrue(h.statusLines.contains("done Done|report visible"))

        var p = TaskPlan()
        _ = try? p.evaluate(.say(text: "PLAN|U:change"), on: editor(""), touched: false)
        XCTAssertThrowsError(try p.acceptReadReview("PASS|changed", screen: editor("")))
    }

    func testReadOnlyCannotTypeOrTapKeyboard() throws {
        let page = editor("original")
        for action in [Action.tapPoint(x: 100, y: 675), .type(text: "x"), .enter, .tap(element: 1)] {
            var p = TaskPlan()
            _ = try p.evaluate(.say(text: "PLAN|R:inspect"), on: page, touched: false)
            XCTAssertEqual(try p.evaluate(action, on: page, touched: false), .retry)
        }
    }

    func testLongWaitIsBounded() async {
        let h = Harness { $0.planned = true }
        h.model.reply(.say(text: "PLAN|U:inspect"))
        h.model.reply(.wait(seconds: 10))
        h.model.reply(.say(text: "CHECK|1|ready"), .done(summary: "ok"))
        h.model.reply(.say(text: "PASS|ready"))
        await h.say("inspect")
        await h.backToListening()
        XCTAssertEqual(h.phone.performed.values, [.wait(seconds: 1)])
    }

    func testNewDocumentRequiresFreshEditorAndFullReadback() throws {
        var p = TaskPlan()
        let list = Screens.screen(app: "editor", Screens.column([("Button","New Document","")]))
        _ = try p.evaluate(.say(text: "PLAN|U:read|S:compose|W:insert"), on: list, touched: false)
        _ = try p.evaluate(.say(text: "CHECK|1|read"), on: list, touched: false)
        try p.finishSummary("draft", on: list)
        XCTAssertEqual(try p.evaluate(.say(text: "opening editor"), on: list, touched: false), .consume)
        XCTAssertFalse(p.readyToInsert(on: editor("")))
        p.performed(.tap(element: 1), on: list)
        XCTAssertFalse(p.readyToInsert(on: editor("old")))
        XCTAssertFalse(p.readyToInsert(on: editor("", app: "other")))
        XCTAssertTrue(p.readyToInsert(on: editor("")))
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|3|empty editor"), on: editor(""), touched: false), .retry)
        XCTAssertThrowsError(try p.confirmInsertion(on: editor("draft")))
        p.performed(.type(text: "draft"), on: editor(""))
        var resumed = TaskPlan(resume: p.snapshot("interrupted"))
        XCTAssertTrue(resumed.needsWriteReview)
        XCTAssertThrowsError(try resumed.confirmExisting(on: editor("dra")))
        try resumed.confirmExisting(on: editor("draft"))
        XCTAssertTrue(resumed.snapshot("done").completed)
        XCTAssertThrowsError(try p.confirmInsertion(on: editor("dra")))
        try p.confirmInsertion(on: editor("draft"))
        XCTAssertTrue(p.snapshot("done").completed)
    }

    func testMixedPlanRequiresKindsAndCannotSubstituteDraftForWrite() throws {
        var p = TaskPlan()
        let a = Screens.home
        XCTAssertEqual(try p.evaluate(.say(text: "PLAN|Q:A:A price|compare|save"), on: a, touched: false), .retry)
        XCTAssertEqual(try p.evaluate(.say(text: "PLAN|Q:A:A price|S:choose|S:compose|U:save"), on: a, touched: false), .consume)
        try p.finishLookup("A 10", screen: a)
        try p.finishSummary("choose A", on: a)
        try p.finishSummary("draft", on: a)
        XCTAssertEqual(p.current, "U:save")
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|4|draft"), on: a, touched: false), .retry)
        XCTAssertEqual(try p.evaluate(.done(summary: "saved"), on: a, touched: false), .retry)
        let resumed = TaskPlan(resume: p.snapshot("paused"))
        XCTAssertEqual(resumed.current, "U:save")
        XCTAssertEqual(resumed.verifiedFacts, "A 10\nchoose A\ndraft")
    }

    func testIntermediateCompositionThenDeviceAction() async {
        let h = Harness { $0.planned = true }
        h.model.reply(.say(text: "PLAN|U:read|S:compose|U:open editor"))
        h.model.reply(.say(text: "CHECK|1|source"))
        h.model.reply(.say(text: "PASS|source"))
        h.model.reply(.say(text: "draft from source"))
        h.model.reply(.open(app: "Editor"))
        h.model.reply(.say(text: "CHECK|3|editor"), .done(summary: "verified"))
        h.model.reply(.say(text: "PASS|editor visible"))
        await h.say("read, compose, open editor")
        await h.backToListening()
        XCTAssertEqual(h.phone.performed.values, [.open(app: "Editor")])
        XCTAssertTrue(h.model.requests.values.contains { !$0.readOnlyReview && $0.instruction.contains("draft from source") })
        XCTAssertTrue(h.statusLines.contains("done Done|verified\nsource\ndraft from source\neditor visible"))
    }

    func testMustPlanBeforeActingAndReobserveBeforeDone() async {
        let h = Harness { $0.planned = true }
        h.model.reply(.say(text: "PLAN|read map"))
        h.model.reply(.open(app: "Maps"), .done(summary: "premature"))
        h.model.reply(.say(text: "CHECK|1|map visible"), .done(summary: "verified"))
        h.model.reply(.say(text: "PASS|map visible"))
        await h.say("check map")
        await h.backToListening()
        XCTAssertEqual(h.phone.performed.values, [.open(app: "Maps")])
        XCTAssertEqual(h.model.requests.count, 4)
        XCTAssertTrue(h.model.requests.values.last!.readOnlyReview)
        XCTAssertTrue(h.statusLines.contains("done Done|verified\nmap visible"))
    }

    func testFinalCheckpointPreventsFurtherNavigation() async {
        let h = Harness { $0.planned = true }
        h.model.reply(.say(text: "PLAN|inspect"))
        h.model.reply(.say(text: "CHECK|1|panel visible"), .tap(element: 1))
        h.model.reply(.say(text: "PASS|panel visible"))
        h.model.reply(.done(summary: "checked"))
        await h.say("inspect")
        await h.backToListening()
        XCTAssertTrue(h.phone.performed.values.isEmpty)
        XCTAssertTrue(h.statusLines.contains("done Done|checked\npanel visible"))
    }

    func testNoSkippingOrDoubleCounting() throws {
        var p = TaskPlan()
        let screen = Screens.home
        XCTAssertEqual(try p.evaluate(.say(text: "PLAN|read|compare"), on: screen, touched: false), .consume)
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|2|skip"), on: screen, touched: false), .retry)
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|1|first"), on: screen, touched: false), .consume)
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|2|same"), on: screen, touched: false), .retry)
        XCTAssertEqual(try p.evaluate(.done(summary: "stop"), on: screen, touched: false), .retry)
        XCTAssertTrue(p.guidance(now: Date()).contains("compare · 待验证"))
    }

    func editor(_ text: String, app: String = "editor") -> Observation {
        var fields = Screens.column([("TextView", "Document", ""), ("MenuItem", "Select All", "")])
        fields[0].editorValue = text
        return Screens.screen(app: app, keyboardVisible: true, fields)
    }

    func testSelectionBoundToDocumentAndApp() throws {
        var p = TaskPlan()
        let original = editor("original")
        let write = Action.type(text: "updated")
        _ = try p.evaluate(.say(text: "PLAN|edit"), on: original, touched: false)
        XCTAssertEqual(try p.evaluate(write, on: original, touched: false), .retry)
        p.performed(.tap(element: 2), on: original)
        var changed = p
        XCTAssertEqual(try changed.evaluate(write, on: editor("other"), touched: false), .retry)
        XCTAssertEqual(try p.evaluate(write, on: editor("original", app: "another"), touched: false), .retry)
        XCTAssertEqual(try p.evaluate(write, on: original, touched: false), .execute)
        p.performed(write, on: original)
        XCTAssertEqual(try p.evaluate(.done(summary: "ok"), on: original, touched: true), .retry)
        XCTAssertThrowsError(try p.evaluate(write, on: editor("originalupdated"), touched: false))
        XCTAssertEqual(try p.evaluate(.say(text: "CHECK|1|updated"), on: editor("updated"), touched: false), .consume)
        XCTAssertThrowsError(try p.evaluate(write, on: editor("updated"), touched: false))
    }

    func testRoundTripAvoidsWrongControlButAllowsDifferentOne() throws {
        var p = TaskPlan()
        let a = Screens.screen(app: "store", Screens.column([("Button", "", ""), ("Button", "", "")]))
        let b = Screens.screen(app: "store", Screens.column([("Button", "Cancel", "")]))
        _ = try p.evaluate(.say(text: "PLAN|inspect"), on: a, touched: false)
        p.performed(.tap(element: 1), on: a)
        p.observe(b)
        p.performed(.tap(element: 1), on: b)
        p.observe(a)
        XCTAssertTrue(p.guidance(now: Date(), screen: a).contains("Cancel"))
        XCTAssertEqual(p.availableControls(a).elements.map(\.index), [2])
        XCTAssertEqual(try p.evaluate(.tap(element: 1), on: a, touched: false), .retry)
        XCTAssertEqual(try p.evaluate(.tap(element: 2), on: a, touched: false), .execute)
    }

    func testRepeatedTargetStopsWithoutProgress() throws {
        var p = TaskPlan()
        let s = editor("")
        _ = try p.evaluate(.say(text: "PLAN|compose"), on: s, touched: false)
        for _ in 0..<3 { _ = try p.evaluate(.tap(element: 1), on: s, touched: false) }
        XCTAssertThrowsError(try p.evaluate(.tap(element: 1), on: s, touched: false))
    }
}
