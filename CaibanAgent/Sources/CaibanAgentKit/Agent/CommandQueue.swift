import Foundation

/// One command at a time, in the order they arrive, each with a deadline.
///
/// Space and window actions drive the Dock and other apps through Accessibility: two at once
/// would fight over Mission Control, and any one can stall on an app that does not answer. In
/// the old menu they ran on the main thread, where a stalled one froze the menu, the status
/// timer and the peer answers that hop through the main thread.
///
/// - Serial: work runs on one queue, never on the main thread.
/// - Deadline: `completion(nil)` is called when the deadline passes, whether the command is still
///   waiting its turn (then it is never started) or still running (then it is told to unwind,
///   see ActionContext, and whatever it returns later is dropped).
/// - `completion` is called exactly once.
public final class CommandQueue {
    private let worker: DispatchQueue
    private let watchdog: DispatchQueue
    private let lock = NSLock()
    private var waiting = 0

    public init(label: String) {
        worker = DispatchQueue(label: label, qos: .userInitiated)
        watchdog = DispatchQueue(label: label + ".deadline", qos: .userInitiated)
    }

    /// Commands submitted and not yet finished or given up on.
    public var depth: Int { lock.lock(); defer { lock.unlock() }; return waiting }

    public func submit<T>(id: String, timeout: TimeInterval, work: @escaping (ActionContext) -> T,
                          completion: @escaping (T?) -> Void) {
        let context = ActionContext(id: id, deadline: .now() + timeout)
        let once = Once()
        lock.lock(); waiting += 1; lock.unlock()
        let finish: (T?) -> Void = { [self] value in
            guard once.claim() else { return }
            lock.lock(); waiting -= 1; lock.unlock()
            completion(value)
        }
        watchdog.asyncAfter(deadline: context.deadline) {
            context.cancel()
            finish(nil)
        }
        worker.async {
            guard !context.isCancelled else { finish(nil); return }   // its turn came too late: not started
            ActionContext.current = context
            let value = work(context)
            ActionContext.current = nil
            finish(value)
        }
    }
}

final class Once {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}

/// The agent's one action queue. Hub commands, another Mac's desktop actions and the old board
/// requests all go through it, so two of them can never drive Mission Control at once.
public final class ActionRunner {
    public static let shared = ActionRunner()
    public let queue = CommandQueue(label: "caiban.actions")

    public func run<T>(id: String, timeout: TimeInterval, work: @escaping () -> T, completion: @escaping (T?) -> Void) {
        queue.submit(id: id, timeout: timeout, work: { _ in work() }, completion: completion)
    }
}
