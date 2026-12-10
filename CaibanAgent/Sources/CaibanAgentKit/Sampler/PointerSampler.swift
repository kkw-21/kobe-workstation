// The pointer ("which Mac has the mouse, and which screen").
//
// Moved from PeerPointer in shared/peer_link.swift. That class was compiled into MouseBridge,
// the VN11 runtime and the menu, so three processes each read the pointer every 40 ms. Here it
// is created once: press routing on every channel, the haptic screen announcer, the answers
// given to other Macs and the status all read this one object, so they cannot disagree.

import ApplicationServices
import Dispatch
import Foundation

/// Where the pointer is.
public enum PeerPlace: Equatable {
    case here(display: UInt32)
    /// On the other Mac. An older receiver does not say which display, or
    /// whether it is that Mac's own screen.
    case there(display: UInt32?, builtin: Bool?)

    public var isHere: Bool {
        if case .here = self { return true }
        return false
    }
}

/// The rule behind every answer to "which Mac has the pointer": the one whose
/// pointer moved last. While Universal Control has the pointer on the other
/// Mac, this Mac's pointer stands still.
public func peerPointerIsThere(localIdleMs: Int, peerIdleMs: Int) -> Bool {
    peerIdleMs < localIdleMs
}

public typealias PointerAnswer = (idleMs: Int, display: UInt32?, builtin: Bool?)

public final class PointerSampler {
    public static let shared = PointerSampler()
    /// How many samplers this process has started. The agent's contract is exactly one.
    public private(set) static var started = 0

    private let queue = DispatchQueue(label: "caiban.sampler.pointer")
    private let askQueue = DispatchQueue(label: "caiban.sampler.pointer.ask")
    private var timer: DispatchSourceTimer?
    private var lastLocation = CGPoint(x: -1, y: -1)
    private var lastMoved = DispatchTime.now()
    private var moves = 0             // counts movements, to spot a stale answer
    private var asked = true          // nothing to ask until the pointer has moved
    private var asking = false
    private var ticks = 0
    private var hereDisplay: UInt32 = 0
    private var place = PeerPlace.here(display: 0)

    private var followsPeer: () -> Bool = { false }
    private var askPeer: (() -> PointerAnswer?)?
    private var observers: [(_ from: PeerPlace, _ to: PeerPlace) -> Void] = []

    /// For whoever wants to be told where the pointer goes. Called on the sampler's own queue;
    /// must not call back into this object.
    public func observe(_ onChange: @escaping (_ from: PeerPlace, _ to: PeerPlace) -> Void) {
        queue.sync { observers.append(onChange) }
    }

    /// Sender only: how to ask the other Mac where its pointer is, and whether anyone wants the
    /// pointer followed while it is over there (read on every tick). Without this the other Mac
    /// is only asked when a button is pressed.
    public func followPeer(ask: @escaping () -> PointerAnswer?, while follows: @escaping () -> Bool) {
        queue.sync {
            askPeer = ask
            followsPeer = follows
        }
    }

    /// Reads the pointer once without starting the timer (the self-test).
    public func sampleOnce() {
        queue.sync {
            guard let location = CGEvent(source: nil)?.location else { return }
            lastLocation = location
            hereDisplay = displayAt(location)
            place = .here(display: hereDisplay)
        }
    }

    public func start() {
        queue.sync {
            guard timer == nil else { return }
            PointerSampler.started += 1
            if let location = CGEvent(source: nil)?.location {
                lastLocation = location
                hereDisplay = displayAt(location)
                place = .here(display: hereDisplay)
            }
            let source = DispatchSource.makeTimerSource(queue: queue)
            source.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(10))
            source.setEventHandler { [weak self] in self?.tick() }
            source.resume()
            timer = source
        }
    }

    public var isRunning: Bool { queue.sync { timer != nil } }
    /// How long ago the person last moved this Mac's pointer.
    public var movementIdleMs: Int? { queue.sync { moves > 0 ? msSince(lastMoved) : nil } }
    public var idleMs: Int { queue.sync { msSince(lastMoved) } }
    /// The display this Mac's pointer is on.
    public var display: UInt32 { queue.sync { hereDisplay } }
    public var current: PeerPlace { queue.sync { place } }
    public var location: CGPoint { queue.sync { lastLocation } }

    /// Sender, when a button is pressed: asks the other Mac now and returns
    /// true when the pointer is there. No answer in time means here. Asking
    /// runs nothing on the other Mac.
    func pressBelongsToPeer(localIdleMs: Int, ask: () -> PointerAnswer?) -> Bool {
        guard let answer = ask() else { return false }
        let there = peerPointerIsThere(localIdleMs: localIdleMs, peerIdleMs: answer.idleMs)
        queue.async { [self] in
            if there {
                set(.there(display: answer.display.flatMap { $0 == 0 ? nil : $0 }, builtin: answer.builtin))
            } else if !place.isHere {
                set(.here(display: hereDisplay))
            }
        }
        return there
    }

    private func msSince(_ time: DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - time.uptimeNanoseconds) / 1_000_000)
    }

    private func displayAt(_ point: CGPoint) -> UInt32 {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        CGGetDisplaysWithPoint(point, 1, &id, &count)
        return count > 0 ? id : hereDisplay
    }

    private func set(_ new: PeerPlace) {
        guard new != place else { return }
        let old = place
        place = new
        for observer in observers { observer(old, new) }
    }

    private func tick() {
        guard let location = CGEvent(source: nil)?.location else { return }
        if location != lastLocation {
            lastLocation = location
            lastMoved = .now()
            moves += 1
            asked = false
            hereDisplay = displayAt(location)
            set(.here(display: hereDisplay))
            return
        }
        guard let ask = askPeer, followsPeer() else { return }
        if !place.isHere {
            // A few times a second: which of its displays is the pointer on?
            ticks += 1
            guard ticks % 3 == 0, !asking else { return }
            asking = true
            askQueue.async { [self] in
                let answer = ask()
                queue.async { [self] in
                    asking = false
                    guard !place.isHere, let answer, let display = answer.display, display != 0 else { return }
                    set(.there(display: display, builtin: answer.builtin))
                }
            }
            return
        }
        // This Mac's pointer has just come to rest: has it gone to the other
        // Mac? Asked once per rest, and only believed while that pointer is
        // moving right now.
        guard !asked, msSince(lastMoved) >= 120 else { return }
        asked = true
        let movesWhenAsked = moves
        askQueue.async { [self] in
            guard let answer = ask(), answer.idleMs < 400 else { return }
            queue.async { [self] in
                // Not if the pointer has moved here since asking, or if the
                // other Mac's pointer stopped before this one did: that is the
                // pointer having just come back, not having left.
                guard moves == movesWhenAsked, place.isHere,
                      peerPointerIsThere(localIdleMs: msSince(lastMoved), peerIdleMs: answer.idleMs) else { return }
                set(.there(display: answer.display.flatMap { $0 == 0 ? nil : $0 }, builtin: answer.builtin))
            }
        }
    }
}
