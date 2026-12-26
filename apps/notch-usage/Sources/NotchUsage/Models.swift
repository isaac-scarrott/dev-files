import Foundation
import UsageForecast

// Types every provider shares: a window reading, what a poll came to, when to poll next, and the
// rules that turn a projection into "is this a wall". Nothing here knows about a specific provider
// or about drawing.

struct UsageWindow: Equatable, Codable {
    let utilization: Double
    let resetsAt: Date?
    /// When a poll first found this window at its limit.
    var exhaustedSince: Date? = nil

    /// Keeps the first sighting at the limit across polls of the same window. 99.6% reads as 100,
    /// so it counts as out. A window that has reset, or dropped below the limit, carries nothing.
    func carryingExhaustion(from old: UsageWindow?, at now: Date) -> UsageWindow {
        var next = self
        next.exhaustedSince = nil
        guard utilization.rounded() >= 100 else { return next }
        let sameWindow = old.map { o in
            switch (o.resetsAt, resetsAt) {
            case let (a?, b?): return abs(a.timeIntervalSince(b)) < 120
            // No reset time either side: nothing says the window changed, so keep the sighting.
            case (nil, nil): return true
            default: return false
            }
        } ?? false
        next.exhaustedSince = sameWindow ? old?.exhaustedSince ?? now : now
        return next
    }

    /// Where this window is heading, from this reading and recent history. A reset that came and went
    /// before the reading means the window refilled, so the reading itself is stale.
    func projection(_ kind: WindowKind, at: Date, history: [Sample] = []) -> Projection {
        if let resetsAt, resetsAt <= at { return .zeroed(at: at) }
        return Forecast.project(
            kind,
            current: Sample(at: at, utilization: utilization, resetsAt: resetsAt, exhaustedSince: exhaustedSince),
            history: history
        )
    }
}

extension [Sample] {
    /// Readings kept for the burn rate: two hours is well past the 45 minutes the forecast looks back.
    static let kept: TimeInterval = 2 * 3600

    func recording(_ window: UsageWindow, at now: Date) -> [Sample] {
        filter { now.timeIntervalSince($0.at) < Self.kept }
            + [Sample(at: now, utilization: window.utilization, resetsAt: window.resetsAt)]
    }
}

enum Outcome: Sendable {
    case ok
    /// Also used for auth failures: retrying a dead token sooner than a rate limit would buys nothing.
    case rateLimited(retryAfter: TimeInterval?)
    case failed
}

/// When a source may next be polled. Anthropic rate-limits its usage endpoint hard (and Claude Code's
/// own polling shares the budget), so everything polls at most every 5 minutes and backs off to 30 on
/// a 429. The keys are written to the snapshot, so they must not change.
struct PollSchedule: Codable, Equatable {
    var nextAttempt: Date = .distantPast
    var backoff: TimeInterval = 0

    static let minInterval: TimeInterval = 5 * 60
    static let maxBackoff: TimeInterval = 30 * 60
    static let failureRetry: TimeInterval = 60

    static func reschedule(_ schedule: PollSchedule, after outcome: Outcome, now: Date) -> PollSchedule {
        // Jitter keeps the accounts from all firing in the same second.
        let jitter = TimeInterval.random(in: 0...20)
        var next = schedule
        switch outcome {
        case .ok:
            next.backoff = 0
            next.nextAttempt = now + minInterval + jitter
        case .rateLimited(let retryAfter):
            next.backoff = min(max(schedule.backoff * 2, minInterval), maxBackoff)
            next.nextAttempt = now + max(next.backoff, retryAfter ?? 0) + jitter
        case .failed:
            next.nextAttempt = now + failureRetry + jitter
        }
        return next
    }
}

func parseISODate(_ string: String) -> Date? {
    let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    let plain = Date.ISO8601FormatStyle()
    return (try? fractional.parse(string)) ?? (try? plain.parse(string))
}

func makeISODecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { decoder in
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let date = parseISODate(string) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Not an ISO 8601 date: \(string)"))
        }
        return date
    }
    return decoder
}

// MARK: - Walls

/// A window that is out now, or will be before it resets. An exhausted window is a wall even with no
/// reset time: nothing refills it until one appears. A reset time already past means it has refilled,
/// so it is no wall at all. 99.6% reads as 100, so rounding decides what counts as out.
func wall(_ p: Projection) -> Blackout? {
    if let resetsAt = p.resetsAt, resetsAt <= p.at { return nil }
    if p.utilization.rounded() >= 100 { return Blackout(start: p.exhaustsAt ?? p.at, end: p.resetsAt) }
    guard let resetsAt = p.resetsAt, let out = p.exhaustsAt, out < resetsAt else { return nil }
    return Blackout(start: out, end: resetsAt)
}

/// `wall` as seen at `now`: a reset that is already behind us refilled the window, so it is no wall.
func wall(_ p: Projection, now: Date) -> Blackout? {
    guard let b = wall(p), b.end.map({ $0 > now }) ?? true else { return nil }
    return b
}

extension Projection {
    /// Amber means one thing: this window will stop you before it resets, or already has. A high reading
    /// with no pace to project from is not a warning; every surface reads this same rule.
    var warns: Bool { isExhausted || runsOutBeforeReset }

    /// A window whose reset had already passed when it was read: it refilled, so it reads zero.
    static func zeroed(at: Date) -> Projection {
        Projection(at: at, utilization: 0, resetsAt: nil, rate: nil, projected: 0, exhaustsAt: nil)
    }

    /// The shape `zeroed(at:)` produces: no rate, no reset and a projection of exactly zero. `Forecast`
    /// never returns this for a live reading, so it is unambiguous.
    var justReset: Bool {
        utilization == 0 && resetsAt == nil && rate == nil && projected == 0 && exhaustsAt == nil
    }
}
