import XCTest

/// Runs the real app in the simulator. `make porthole-ui-test` starts it; see README for the live test.
@MainActor
final class AppTests: XCTestCase {
    private let app = XCUIApplication()
    private var live: String? { ProcessInfo.processInfo.environment["PORTHOLE_HOST"] }

    override func setUp() async throws { continueAfterFailure = false }

    /// Settings as the app stores them, passed the way launch arguments override defaults.
    /// Without `paired`, the app starts with an empty keyring, and what it pairs with isn't kept with the real ones.
    private func launch(paired: Bool = false, sample: Bool = false, _ preferences: String = #"{"size":"uhd","fps":60,"sharpText":true,"separateWindows":true,"takeOver":false}"#) {
        func data(_ json: String) -> String { "<" + Data(json.utf8).map { String(format: "%02x", $0) }.joined() + ">" }
        app.launchArguments = ["-preferences", data(preferences)] + (paired ? [] : ["-keyring", "test-\(UUID().uuidString)"]) + (sample ? ["-sample", "YES"] : [])
        app.launch()
    }

    func testFirstRun() {
        launch()
        XCTAssert(app.staticTexts["No Computers"].waitForExistence(timeout: 15))
        app.buttons["Settings"].firstMatch.tap()
        XCTAssert(app.switches["Separate windows"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
        app.buttons["Diagnostics"].firstMatch.tap()
        XCTAssert(app.staticTexts["Diagnostics"].waitForExistence(timeout: 5))
        app.buttons["Done"].firstMatch.tap()
    }

    func testPublicDemoAndPlans() {
        launch()
        let sample = app.buttons["Sample workspace"].firstMatch
        XCTAssert(sample.waitForExistence(timeout: 15))
        sample.tap()
        XCTAssert(app.buttons["Disconnect"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Disconnect"].firstMatch.tap()
        XCTAssert(app.buttons["Unlimited"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Unlimited"].firstMatch.tap()
        XCTAssert(app.buttons["Restore purchases"].firstMatch.waitForExistence(timeout: 10))
    }

    func testUnreachableComputerSaysSo() {
        launch()
        XCTAssert(app.staticTexts["No Computers"].waitForExistence(timeout: 15))
        pair("127.0.0.1")
        // The button turns back into Pair once the attempt has failed.
        XCTAssert(app.buttons["Pair"].waitForExistence(timeout: 20))
    }

    /// Uses the made-up computer that debug builds have, so it needs no real one.
    func testDesktopControls() {
        launch(sample: true)
        let computer = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Sample'")).firstMatch
        XCTAssert(computer.waitForExistence(timeout: 15))
        computer.tap()
        let desktop = app.descendants(matching: .any)["Desktop of Sample"].firstMatch
        XCTAssert(desktop.waitForExistence(timeout: 10))
        app.buttons["Windows"].firstMatch.tap()
        let popOut = app.buttons["Pop Out Sample window"].firstMatch
        XCTAssert(popOut.waitForExistence(timeout: 5))
        popOut.tap()
        let back = app.buttons["Return to Desktop"].firstMatch
        XCTAssert(back.waitForExistence(timeout: 10))
        back.tap()
        XCTAssert(desktop.waitForExistence(timeout: 10))
        app.buttons["Disconnect"].firstMatch.tap()
        XCTAssert(computer.waitForExistence(timeout: 10))
        computer.tap()
        XCTAssert(desktop.waitForExistence(timeout: 10))
        // Last, because an open panel hides everything behind it from the test.
        app.buttons["Keys"].firstMatch.tap()
        XCTAssert(app.buttons["Esc"].waitForExistence(timeout: 5))
        for name in ["Esc", "Return", "Launch", "Full"] {
            let key = app.buttons[name].firstMatch
            XCTAssert(key.isHittable, "\(name) can't be reached")
            #if os(iOS)
            // A key cut off by the edge still counts as reachable, so check where its edges are.
            XCTAssert(app.windows.firstMatch.frame.contains(key.frame), "\(name) is cut off")
            #endif
        }
    }

    private func pair(_ address: String) {
        app.buttons["Add Computer"].firstMatch.tap()
        let field = app.textFields["Name or address"]
        XCTAssert(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(address + "\n")
    }

    /// Taps a spot given as fractions from the top left. XCUITest on visionOS counts a coordinate's
    /// offset from the element's center instead, with up as positive.
    private func tap(_ element: XCUIElement, _ x: Double, _ y: Double) {
        #if os(visionOS)
        element.coordinate(withNormalizedOffset: CGVector(dx: x - 0.5, dy: 0.5 - y)).tap()
        #else
        element.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap()
        #endif
    }

    /// Pairs with a real computer, streams from it and disconnects. Needs PORTHOLE_HOST, someone to enter the PIN it
    /// prints and, to test separate windows, PORTHOLE_WINDOW with the title of a spare one.
    func testLiveComputer() throws {
        guard let live else { throw XCTSkip("Set TEST_RUNNER_PORTHOLE_HOST to a computer's address.") }
        launch(paired: true)
        let known = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", live)).firstMatch
        if !known.waitForExistence(timeout: 6) {
            pair(live)
            let command = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'porthole pair '")).firstMatch
            XCTAssert(command.waitForExistence(timeout: 15))
            print("PORTHOLE-PIN \(command.label.suffix(4))")
            XCTAssert(known.waitForExistence(timeout: 60))
        }
        known.tap()
        let disconnect = app.buttons["Disconnect"]
        XCTAssert(disconnect.waitForExistence(timeout: 40))
        sleep(3)
        // Pops out only a window opened for this, never one somebody is using.
        if let title = ProcessInfo.processInfo.environment["PORTHOLE_WINDOW"] {
            app.buttons["Windows"].firstMatch.tap()
            let popOut = app.buttons["Pop Out \(title)"].firstMatch
            XCTAssert(popOut.waitForExistence(timeout: 5))
            popOut.tap()
            let back = app.buttons["Return to Desktop"].firstMatch
            XCTAssert(back.waitForExistence(timeout: 10))
            sleep(5)
            back.tap()
            sleep(1)
        }
        let desktop = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Desktop of '")).firstMatch
        XCTAssert(desktop.exists)
        tap(desktop, 0.7, 0.6)
        sleep(1)
        tap(desktop, 0.1, 0.9)
        sleep(1)
        tap(desktop, 0.3, 0.3)
        // A locked computer turns its screens off after five seconds. The helper has to keep this one on.
        let asleep = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The computer's screen is asleep")).firstMatch
        XCTAssertFalse(asleep.waitForExistence(timeout: 9))
        disconnect.firstMatch.tap()
        XCTAssert(known.waitForExistence(timeout: 10))
        // Every pinch has to have gone out as a click, the last one in the right place.
        app.buttons["Diagnostics"].firstMatch.tap()
        let log = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '] streaming' OR label CONTAINS '] app '")).firstMatch
        XCTAssert(log.waitForExistence(timeout: 5))
        let session = log.label.components(separatedBy: "streaming").last ?? ""
        let clicks = session.matches(of: /(\d+) clicks/).compactMap { Int($0.1) }.reduce(0, +)
        XCTAssertEqual(clicks, 3)
        XCTAssert(session.contains("pointer at 30% 30%"), "a pinch landed in the wrong place")
    }

    /// Watches a drop heal itself. Needs PORTHOLE_HOST, already paired, and PORTHOLE_DROP. Run
    /// `systemctl --user restart porthole` on the computer once this prints PORTHOLE-LIVE.
    func testReconnectsAfterADrop() throws {
        guard let live, ProcessInfo.processInfo.environment["PORTHOLE_DROP"] != nil else {
            throw XCTSkip("Set TEST_RUNNER_PORTHOLE_HOST and TEST_RUNNER_PORTHOLE_DROP.")
        }
        launch(paired: true)
        let known = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", live)).firstMatch
        XCTAssert(known.waitForExistence(timeout: 10), "pair with testLiveComputer first")
        known.tap()
        let disconnect = app.buttons["Disconnect"].firstMatch
        XCTAssert(disconnect.waitForExistence(timeout: 40))
        print("PORTHOLE-LIVE")
        let trying = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Reconnecting to'")).firstMatch
        XCTAssert(trying.waitForExistence(timeout: 90), "nothing dropped")
        // Every step of a new attempt shows its own text, so what counts is the picture coming back.
        let steps = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Reconnecting to' OR label BEGINSWITH 'Finding' OR label BEGINSWITH 'Preparing' OR label BEGINSWITH 'Starting the stream'")).firstMatch
        let healed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in !steps.exists && disconnect.exists }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [healed], timeout: 45), .completed)
        sleep(4)
        XCTAssert(disconnect.exists && !steps.exists, "it dropped again")
        disconnect.tap()
        XCTAssert(known.waitForExistence(timeout: 10))
    }
}
