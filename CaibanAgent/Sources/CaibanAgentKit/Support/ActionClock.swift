import Foundation

/// The command the action queue is running right now. Space and window actions are long chains of
/// "do, then poll until it shows": they call `actionPause` between polls. Once the command's
/// deadline has passed the pauses shrink to a millisecond, so every count-bounded loop runs out
/// at once and the queue is free again. (Loops bounded by their own clock still finish on it.)
public final class ActionContext {
    public let id: String
    public let deadline: DispatchTime
    private let lock = NSLock()
    private var cancelledFlag = false

    public init(id: String, deadline: DispatchTime) {
        self.id = id
        self.deadline = deadline
    }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag || DispatchTime.now() >= deadline
    }

    public func cancel() {
        lock.lock(); cancelledFlag = true; lock.unlock()
    }

    private static let currentLock = NSLock()
    private static var currentContext: ActionContext?
    /// Only the action queue's worker sets this, around one command.
    public static var current: ActionContext? {
        get { currentLock.lock(); defer { currentLock.unlock() }; return currentContext }
        set { currentLock.lock(); currentContext = newValue; currentLock.unlock() }
    }
}

/// `Thread.sleep` for action code. See `ActionContext`.
func actionPause(_ seconds: TimeInterval) {
    if ActionContext.current?.isCancelled == true {
        Thread.sleep(forTimeInterval: 0.001)
    } else {
        Thread.sleep(forTimeInterval: seconds)
    }
}

/// Runs a helper tool and waits for it, but never longer than `timeout`: an `open` or `osascript`
/// that hangs (a permission sheet, a stuck Dock) must not hold the action queue. Returns the exit
/// status, or nil when it could not start or was stopped at the timeout.
@discardableResult
func runTool(_ path: String, _ arguments: [String], timeout: TimeInterval = 5) -> Int32? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: path)
    task.arguments = arguments
    task.standardOutput = FileHandle.nullDevice
    task.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    task.terminationHandler = { _ in done.signal() }
    do { try task.run() } catch { return nil }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        task.terminate()
        return nil
    }
    return task.terminationStatus
}

/// AppKit-only steps (a window, TIS keyboard layout) hop to the main thread for just that step.
func onMain<T>(_ work: () -> T) -> T {
    Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
}
