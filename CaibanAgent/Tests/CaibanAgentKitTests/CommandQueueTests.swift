import XCTest
@testable import CaibanAgentKit

final class CommandQueueTests: XCTestCase {
    func testOneAtATimeInOrderOffTheMainThread() {
        let queue = CommandQueue(label: "test.serial")
        let lock = NSLock()
        var running = 0, mostAtOnce = 0, order: [Int] = [], onMain = false
        let done = expectation(description: "all finished")
        done.expectedFulfillmentCount = 12
        for index in 0..<12 {
            // Submitted from many threads at once, as the hub and the peer link would.
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(index * 2)) {
                queue.submit(id: "\(index)", timeout: 5, work: { _ -> Int in
                    lock.lock(); running += 1; mostAtOnce = max(mostAtOnce, running); order.append(index); onMain = onMain || Thread.isMainThread; lock.unlock()
                    Thread.sleep(forTimeInterval: 0.01)
                    lock.lock(); running -= 1; lock.unlock()
                    return index
                }) { value in
                    XCTAssertEqual(value, index)
                    done.fulfill()
                }
            }
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(mostAtOnce, 1, "two actions never drive Mission Control together")
        XCTAssertEqual(order, Array(0..<12), "first come, first served")
        XCTAssertFalse(onMain)
        XCTAssertEqual(queue.depth, 0)
    }

    func testARunningCommandIsGivenUpOnAtItsDeadline() {
        let queue = CommandQueue(label: "test.timeout")
        let answered = expectation(description: "answered once")
        let release = DispatchSemaphore(value: 0)
        let started = Date()
        var answers: [String?] = []
        var sawCancel = false
        queue.submit(id: "stuck", timeout: 0.2, work: { context -> String in
            release.wait()                       // an app that does not answer
            sawCancel = context.isCancelled
            return "late"
        }) { value in
            answers.append(value)
            XCTAssertEqual(Date().timeIntervalSince(started), 0.2, accuracy: 0.15)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 2)
        XCTAssertEqual(answers.count, 1)
        XCTAssertNil(answers[0], "nil is the timeout")
        release.signal()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(answers.count, 1, "what it returned afterwards is dropped, not delivered twice")
        XCTAssertTrue(sawCancel, "the work is told to unwind")
    }

    func testACommandWhoseTurnComesTooLateNeverStarts() {
        let queue = CommandQueue(label: "test.queued")
        let first = expectation(description: "first"), second = expectation(description: "second"), third = expectation(description: "third")
        var secondRan = false
        queue.submit(id: "slow", timeout: 2, work: { _ in Thread.sleep(forTimeInterval: 0.4); return 1 }) { XCTAssertEqual($0, 1); first.fulfill() }
        queue.submit(id: "impatient", timeout: 0.1, work: { _ -> Int in secondRan = true; return 2 }) { XCTAssertNil($0); second.fulfill() }
        queue.submit(id: "patient", timeout: 2, work: { _ in 3 }) { XCTAssertEqual($0, 3); third.fulfill() }
        wait(for: [second, first, third], timeout: 3, enforceOrder: true)
        XCTAssertFalse(secondRan)
    }

    func testPausesCollapseOnceTheDeadlineHasPassed() {
        let queue = CommandQueue(label: "test.pause")
        let finished = expectation(description: "the loop ran out")
        var elapsed = 0.0
        queue.submit(id: "poller", timeout: 0.1, work: { _ -> Bool in
            let started = Date()
            for _ in 0..<40 { actionPause(0.1) }     // 4 s of polling, as the moved Space code does
            elapsed = Date().timeIntervalSince(started)
            finished.fulfill()
            return true
        }) { XCTAssertNil($0) }
        wait(for: [finished], timeout: 3)
        XCTAssertLessThan(elapsed, 0.6, "after its deadline a count-bounded loop frees the queue at once")
        // Outside a command a pause is a plain sleep.
        let started = Date()
        actionPause(0.05)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.045)
    }

    func testHelperToolsHaveABoundedWait() {
        XCTAssertEqual(runTool("/usr/bin/true", []), 0)
        XCTAssertEqual(runTool("/usr/bin/false", []), 1)
        let started = Date()
        XCTAssertNil(runTool("/bin/sleep", ["5"], timeout: 0.2), "a tool that hangs is stopped")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertNil(runTool("/no/such/tool", []))
    }

    // MARK: commands -> actions

    private func command(_ kind: String, _ payload: [String: Any]) -> HubMessage.Command {
        HubMessage.Command(id: UUID().uuidString, kind: kind, payload: payload)
    }
    private func plan(_ kind: String, _ payload: [String: Any], hasPeer: Bool = false) throws -> CommandRouter.Plan {
        try CommandRouter.plan(command(kind, payload), localMachine: "Desk", hasPeer: hasPeer) { $0 == "D-UUID" || $0 == "3" ? "D-UUID" : nil }
    }

    func testCommandsMapOntoTheMovedActions() throws {
        XCTAssertEqual(try plan("space.switch", ["display_id": "D-UUID", "space_uuid": "S1"]), .init(side: "local", machine: "Desk", display: "D-UUID", action: "S1"))
        XCTAssertEqual(try plan("space.switch", ["machine": "Desk", "display_id": 3, "space_uuid": "S1"]).display, "D-UUID", "a display number is accepted too")
        XCTAssertEqual(try plan("space.create", ["display_id": "D-UUID"]).action, "create")
        XCTAssertEqual(try plan("space.close", ["display_id": "D-UUID", "space_uuid": "S1"]).action, "close-and-return/S1")
        XCTAssertEqual(try plan("space.close", ["display_id": "D-UUID", "space_uuid": "S1", "return_to_neighbor": false]).action, "close/S1")
        XCTAssertEqual(CommandRouter.summary(["reading": [:], "selected": "S0"])["selected"] as? String, "S0")
        XCTAssertEqual(try plan("window.open", ["app": "codex", "display_id": "D-UUID", "space_uuid": "S1", "ticket": ["id": "T", "title": "t"]]).action, "codex/S1")
        XCTAssertEqual(try plan("window.open", ["app": "claude", "display_id": "D-UUID", "space_uuid": "S1"]).action, "claude-code-tab/S1")
        XCTAssertEqual(try plan("window.open", ["app": "claude", "mode": "window", "display_id": "D-UUID", "space_uuid": "S1"]).action, "claude-code-tab/S1", "Claude always opens as a Code tab now")
        XCTAssertEqual(try plan("space.switch", ["display_id": "D-UUID", "empty": true]).action, "empty-desktop")
        // Another Mac: over the peer link, its display UUID passed through untouched.
        XCTAssertEqual(try plan("space.switch", ["machine": "Echo", "display_id": "THEIR-DISPLAY", "space_uuid": "S9"], hasPeer: true),
                       .init(side: "peer", machine: "Echo", display: "THEIR-DISPLAY", action: "S9"))
    }

    func testBadCommandsAreRefusedBeforeAnythingRuns() {
        XCTAssertThrowsError(try plan("space.switch", ["machine": "Echo", "display_id": "X", "space_uuid": "S"])) { XCTAssertEqual($0.localizedDescription, "unknown-machine") }
        XCTAssertThrowsError(try plan("space.switch", ["display_id": "NOPE", "space_uuid": "S"])) { XCTAssertEqual($0.localizedDescription, "unknown-display") }
        XCTAssertThrowsError(try plan("space.switch", ["space_uuid": "S"]))
        XCTAssertThrowsError(try plan("space.switch", ["display_id": "D-UUID"]))
        XCTAssertThrowsError(try plan("space.switch", ["display_id": "D-UUID", "space_uuid": "close/S"]), "a space id cannot smuggle in another action")
        XCTAssertThrowsError(try plan("window.open", ["app": "youtube", "display_id": "D-UUID", "space_uuid": "S"]))
        XCTAssertThrowsError(try plan("window.open", ["display_id": "D-UUID", "space_uuid": "S"]))
    }
}
