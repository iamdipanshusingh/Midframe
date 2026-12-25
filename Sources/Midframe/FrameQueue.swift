import CoreVideo
import Foundation
import MidframeCore

/// A picture waiting to be shown, and when.
struct ScheduledFrame {
    enum Kind: String {
        /// A real frame, delayed so a generated frame can go before it.
        case real
        /// An in-between frame made by frame generation.
        case generated
        /// A real frame shown as soon as possible (frame generation off or standing by).
        case passthrough
    }

    let buffer: CVPixelBuffer
    /// Host time (CACurrentMediaTime seconds) the frame should be on screen.
    let target: Double
    /// Host time the source frame reached Midframe, for latency stats.
    let arrival: Double
    let kind: Kind
    /// For a generated frame, the real frames it sits between (same size), so still text can be kept clean.
    var between: (before: CVPixelBuffer, after: CVPixelBuffer)?
}

/// The hand-off between the processing queue (which schedules frames) and the display thread (which shows them).
/// Frames are kept in target order; the display takes the newest frame that is due at each screen refresh.
final class FrameQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [ScheduledFrame] = []
    private var lastShownTarget = -Double.infinity
    private var lastShownTime: Double?
    private var leads = RollingWindow(capacity: 120)
    private var skipped = 0
    private var late = 0

    func push(_ frame: ScheduledFrame) {
        lock.lock()
        defer { lock.unlock() }
        // Arrived after a later frame was already shown: showing it now would step backwards in time.
        guard frame.target >= lastShownTarget else {
            late += 1
            return
        }
        let index = items.firstIndex { $0.target > frame.target } ?? items.endIndex
        items.insert(frame, at: index)
        // Never let a backlog build up while nothing is shown. Twice what the longest delay needs, so a frame is never
        // dropped before its time.
        while items.count > Int(LatencyBudget.longestDelay * 60) * 2 {
            items.removeFirst()
            skipped += 1
        }
    }

    /// The frame to show on the screen refresh at `displayTime`, or nil to keep the current picture.
    ///
    /// Each frame keeps its spacing from the last frame shown, counted in whole refreshes, so evenly spaced frames
    /// stay evenly spaced even when their targets sit right between two refreshes (where tiny jitter would otherwise
    /// flip them back and forth). Only when that drifts more than ¾ of a refresh from the frame's own target does it
    /// snap back to the nearest refresh. Older due frames are skipped.
    func takeDue(displayTime: Double, refresh: Double, now: Double) -> ScheduledFrame? {
        lock.lock()
        defer { lock.unlock() }
        // A frame is picked up as soon as its time is within half a refresh of `displayTime`, which is this far away.
        // When a monitor is switched on or off, macOS briefly reports refreshes far ahead; those don't count.
        leads.append(min(max(0, displayTime - now), refresh * 3) + refresh / 2)
        var due: ScheduledFrame?
        while let first = items.first, showTime(for: first, refresh: refresh) <= displayTime + refresh / 2 {
            if due != nil { skipped += 1 }
            due = items.removeFirst()
        }
        if let due {
            lastShownTarget = due.target
            lastShownTime = displayTime
        }
        return due
    }

    private func showTime(for frame: ScheduledFrame, refresh: Double) -> Double {
        guard refresh > 0, let lastTime = lastShownTime, lastShownTarget.isFinite else { return frame.target }
        let refreshes = ((frame.target - lastShownTarget) / refresh).rounded()
        let paced = lastTime + refreshes * refresh
        return abs(paced - frame.target) <= refresh * 0.75 ? paced : frame.target
    }

    /// How long before its target a frame must be queued to be shown on time (the worst of the last ~2 s).
    var displayLead: Double {
        lock.lock()
        defer { lock.unlock() }
        return leads.maximum ?? 0.012
    }

    func reset() {
        lock.lock()
        items.removeAll()
        lastShownTarget = -Double.infinity
        lastShownTime = nil
        lock.unlock()
    }

    /// Frames skipped because a newer one was due, and generated frames that came too late; resets the counts.
    func takeCounters() -> (skipped: Int, late: Int) {
        lock.lock()
        defer { skipped = 0; late = 0; lock.unlock() }
        return (skipped, late)
    }
}
