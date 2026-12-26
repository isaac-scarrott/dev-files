import Foundation
import UsageForecast

/// One allowance's windows, in 5 hour / week / month order. Codex, an Antigravity model group and an
/// OpenCode Go key are all this: separate windows that each stop the whole allowance when they run
/// out, and that block one another while they do. Claude is the odd one, a pool of accounts, and has
/// its own forecast.
struct Allowance {
    let fiveHour: Projection?
    let week: Projection?
    let month: Projection?
    /// Whether the provider has a month at all. Where it doesn't, the column stays blank rather than "–".
    let showsMonth: Bool

    init(fiveHour: Projection?, week: Projection?, month: Projection? = nil, showsMonth: Bool = false) {
        self.fiveHour = fiveHour
        self.week = week
        self.month = month
        self.showsMonth = showsMonth
    }

    private var windows: [(label: String, projection: Projection?)] {
        [("5h", fiveHour), ("wk", week), ("mo", month)]
    }

    /// A window that is already at its limit stops the others: each of them is blocked by the exhausted
    /// window that resets last, since that is the wait that matters. No reset time counts as the last wait
    /// of all. A window whose reset has passed has refilled and blocks nothing.
    func blockedBy(now: Date) -> [String?] {
        let out = windows.filter { w in
            guard let p = w.projection, p.isExhausted else { return false }
            return wall(p, now: now) != nil
        }
        guard let last = out.max(by: {
            ($0.projection?.resetsAt ?? .distantFuture) < ($1.projection?.resetsAt ?? .distantFuture)
        }) else {
            return windows.map { _ in nil }
        }
        return windows.map { $0.projection?.isExhausted == true ? nil : "\(last.label) lim" }
    }

    struct Cells: Equatable {
        let fiveHour: MeterCellModel
        let week: MeterCellModel
        let month: MeterCellModel
    }

    func cells(now: Date) -> Cells {
        let blocked = blockedBy(now: now)
        return Cells(
            fiveHour: MeterCellModel(fiveHour, now: now, blockedBy: blocked[0]),
            week: MeterCellModel(week, now: now, blockedBy: blocked[1]),
            month: showsMonth ? MeterCellModel(month, now: now, blockedBy: blocked[2]) : .blank
        )
    }

    /// When this allowance is out, and when it comes back. Windows that are blocked don't count: the
    /// one blocking them already says it. While anything is out now, it is back only when every window
    /// that is out is back; spending the week does not refill the month, and one with no way back means
    /// there is no end to name. An allowance that is out later has its first wall to come.
    func nextOut(now: Date) -> Blackout? {
        let blocked = blockedBy(now: now)
        let walls = zip(windows, blocked).compactMap { window, blocker in
            blocker == nil ? window.projection.flatMap { wall($0, now: now) } : nil
        }
        guard let first = walls.min(by: { $0.start < $1.start }) else { return nil }
        guard first.start <= now.addingTimeInterval(60) else { return first }
        let ongoing = walls.filter { $0.start <= now.addingTimeInterval(60) }
        let end = ongoing.contains { $0.end == nil } ? nil : ongoing.compactMap(\.end).max()
        return Blackout(start: first.start, end: end)
    }
}

extension Projection {
    /// Utilization as seen now: a window whose reset has passed has refilled, so it counts as 0.
    func currentUtilization(at now: Date) -> Double {
        resetsAt.map { $0 <= now } == true ? 0 : utilization
    }
}

extension [Allowance] {
    /// The compact's two bars: the tightest window of each kind across everything listed. When any has
    /// a wall, the bar shows the soonest one's usage in amber; otherwise the fullest one, calm.
    func compactBars(now: Date) -> (fiveHour: CompactBar, longWindow: CompactBar) {
        let blocked = map { $0.blockedBy(now: now) }
        let five = indices.map { (self[$0].fiveHour, blocked[$0][0]) }
        let long = indices.flatMap { [(self[$0].week, blocked[$0][1]), (self[$0].month, blocked[$0][2])] }
        return (Self.tightest(five, now: now), Self.tightest(long, now: now))
    }

    private static func tightest(_ slots: [(Projection?, String?)], now: Date) -> CompactBar {
        let present = slots.compactMap { slot in slot.0.map { (projection: $0, blocked: slot.1) } }
        guard !present.isEmpty else { return .unread }
        let soonest = present
            .compactMap { slot in slot.blocked == nil ? wall(slot.projection, now: now).map { (slot.projection, $0) } : nil }
            .min { $0.1.start < $1.1.start }
        if let soonest { return .window(soonest.0.currentUtilization(at: now), warns: true) }
        return .window(present.map { $0.projection.currentUtilization(at: now) }.max() ?? 0, warns: false)
    }
}
