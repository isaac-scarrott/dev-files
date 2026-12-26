import Foundation
import Testing
import UsageForecast
@testable import NotchUsage

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 86_400
private func minutes(_ m: Double) -> TimeInterval { m * 60 }
private func hours(_ h: Double) -> TimeInterval { h * 3600 }

enum AccountState: CaseIterable, Sendable {
    case slow, fast, fiveOut, weekOut, weekNearlyOut, noFiveLimit
    case held, neverFetched, stale, resetPast, nearFull
}

/// Oldest first, so the deltas read as the pace the forecast measures.
private func samples(at: Date, utilization: Double, ratePerMinute: Double, resetsAt: Date) -> [Sample] {
    (1...5).reversed().map { step in
        Sample(at: at.addingTimeInterval(-minutes(10 * Double(step))),
               utilization: utilization - ratePerMinute * 10 * Double(step),
               resetsAt: resetsAt)
    }
}

private func account(_ state: AccountState, index: Int) -> AccountUsage {
    var a = AccountUsage(id: "a\(index)", label: "account \(index)", org: "Personal")
    a.capacity = index == 1 ? 20 : 5
    a.fetchedAt = now
    let fiveReset = now.addingTimeInterval(hours(4))
    let weekReset = now.addingTimeInterval(6 * day)
    switch state {
    case .slow:
        a.fiveHour = UsageWindow(utilization: 10, resetsAt: fiveReset)
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: now, utilization: 10, ratePerMinute: 0.1, resetsAt: fiveReset)
    case .fast:
        // 1%/min from 60%: out in 40 minutes, well inside the 4h window.
        a.fiveHour = UsageWindow(utilization: 60, resetsAt: fiveReset)
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: now, utilization: 60, ratePerMinute: 1, resetsAt: fiveReset)
    case .fiveOut:
        let reset = now.addingTimeInterval(hours(2))
        a.fiveHour = UsageWindow(utilization: 100, resetsAt: reset,
                                 exhaustedSince: now.addingTimeInterval(-hours(1)))
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: now, utilization: 100, ratePerMinute: 0, resetsAt: reset)
    case .weekOut:
        a.fiveHour = UsageWindow(utilization: 10, resetsAt: fiveReset)
        a.sevenDay = UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(2 * day),
                                 exhaustedSince: now.addingTimeInterval(-day))
        a.history = samples(at: now, utilization: 10, ratePerMinute: 0.1, resetsAt: fiveReset)
    case .weekNearlyOut:
        a.fiveHour = UsageWindow(utilization: 10, resetsAt: fiveReset)
        a.sevenDay = UsageWindow(utilization: 98, resetsAt: now.addingTimeInterval(4 * day))
        a.history = samples(at: now, utilization: 10, ratePerMinute: 0.1, resetsAt: fiveReset)
    case .noFiveLimit:
        a.fiveHour = nil
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
    case .held:
        // Paused, but fast enough that its own pace would say "out in 40m" if it were pooled.
        a.heldBack = true
        a.fiveHour = UsageWindow(utilization: 60, resetsAt: fiveReset)
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: now, utilization: 60, ratePerMinute: 1, resetsAt: fiveReset)
    case .neverFetched:
        a.fetchedAt = nil
    case .stale:
        a.fetchedAt = now.addingTimeInterval(-hours(2))
        let at = a.fetchedAt!
        let reset = now.addingTimeInterval(hours(3))
        a.fiveHour = UsageWindow(utilization: 40, resetsAt: reset)
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: at, utilization: 40, ratePerMinute: 0.1, resetsAt: reset)
    case .resetPast:
        a.fiveHour = UsageWindow(utilization: 50, resetsAt: now.addingTimeInterval(-hours(1)))
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
    case .nearFull:
        let reset = now.addingTimeInterval(hours(2))
        a.fiveHour = UsageWindow(utilization: 99.6, resetsAt: reset,
                                 exhaustedSince: now.addingTimeInterval(-minutes(30)))
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: weekReset)
        a.history = samples(at: now, utilization: 99.6, ratePerMinute: 0, resetsAt: reset)
    }
    return a
}

private func expect(_ condition: Bool, _ message: @autoclosure () -> String) {
    if !condition { Issue.record(Comment(rawValue: message())) }
}

private func expectClose(_ actual: Double?, _ expected: Double,
                         _ message: @autoclosure () -> String, tolerance: Double = 0.01) {
    guard let actual else {
        Issue.record(Comment(rawValue: message() + " (nil)"))
        return
    }
    expect(abs(actual - expected) <= tolerance, "\(message()) \(actual) vs \(expected)")
}

private func ratePerMinute(_ projection: Projection?) -> Double? {
    projection?.rate.map { $0 * 60 }
}

private func snapshot(claude: [AccountUsage] = [], codex: [CodexAccount] = [],
                      antigravity: [AntigravityAccount] = [], go: [GoAccount] = []) -> NotchSnapshot {
    NotchSnapshot(claude: claude, codex: codex, antigravity: antigravity, go: go, now: now)
}

/// What no cell may ever say, whatever it describes.
private func checkWording(_ cell: MeterCellModel, _ tag: String) {
    expect(!cell.timeText.contains("in "), "\(tag) countdown prefix: \(cell.timeText)")
    expect(!cell.timeText.hasPrefix("-") && !cell.timeText.contains(" -"), "\(tag) negative time: \(cell.timeText)")
    expect(!cell.timeText.hasSuffix(" ago"), "\(tag) clock reading: \(cell.timeText)")
}

/// The cell's amber, the ghost bar and the words must describe the same future.
private func checkCell(_ cell: MeterCellModel, _ projection: Projection?, _ tag: String,
                       inPool: Bool = true, blockedBy: String? = nil, noLimit: Bool = false) {
    if noLimit {
        expect(cell.kind == .noLimit && cell.percentText == "No limit", "\(tag) no-limit cell \(cell.kind)")
        return
    }
    guard let projection else {
        expect(cell.kind == .missing && cell.percentText == "–", "\(tag) missing cell \(cell.kind)")
        return
    }
    checkWording(cell, tag)
    expect(cell.kind == .window, "\(tag) kind \(cell.kind)")
    if projection.justReset {
        expect(cell.timeText == "just reset", "\(tag) just-reset text: \(cell.timeText)")
        expect(cell.percentText == "0%", "\(tag) just-reset percent: \(cell.percentText)")
        expect(cell.solid == 0 && cell.projected == 0, "\(tag) just-reset bars \(cell.solid)/\(cell.projected)")
        expect(!cell.warns, "\(tag) just-reset amber")
        expect(!cell.dimmed, "\(tag) just-reset dimmed")
        return
    }
    if projection.resetsAt.map({ $0 <= now }) == true {
        // A reading old enough that its reset passed since: the window refilled, and a past moment
        // must never reach the countdown.
        expect(cell.timeText == "just reset", "\(tag) past-reset text: \(cell.timeText)")
        expect(!cell.warns, "\(tag) past reset still amber")
        expect(cell.solid == 0, "\(tag) past reset still drawn at \(cell.solid)")
        return
    }
    if let blockedBy {
        expect(!cell.warns, "\(tag) blocked cell amber")
        expect(cell.timeText == blockedBy, "\(tag) blocked text: \(cell.timeText)")
        expect(cell.dimmed, "\(tag) blocked cell not dimmed")
        expect(cell.projected == cell.solid, "\(tag) blocked cell projects")
        return
    }
    let out = cell.timeText.hasPrefix("out")
    // Amber is a wall, nothing else: no reading, however high, lights it without one.
    let expected = projection.isExhausted || (inPool && out)
    expect(cell.warns == expected,
           "\(tag) amber \(cell.warns) expected \(expected), text \(cell.timeText), p \(String(describing: projection))")
    expect(cell.warns == (inPool ? projection.warns : projection.isExhausted), "\(tag) amber is not Projection.warns")
    if out, inPool { expect(cell.projected >= 100, "\(tag) out with projected \(cell.projected)") }
    if projection.isExhausted != true && cell.projected >= 100 && inPool {
        expect(out, "\(tag) projected \(cell.projected) but text \(cell.timeText)")
    }
    if projection.isExhausted { expect(!out, "\(tag) exhausted but text starts out") }
    if let exhaustsAt = projection.exhaustsAt, exhaustsAt <= now, !projection.isExhausted {
        expect(cell.timeText == "out now", "\(tag) carried-out window not said now: \(cell.timeText)")
    }
    if !inPool {
        expect(cell.projected == cell.solid, "\(tag) out-of-pool projected \(cell.projected) vs solid \(cell.solid)")
        expect(!out, "\(tag) out-of-pool row claims a schedule: \(cell.timeText)")
        expect(!cell.warns || projection.isExhausted, "\(tag) out-of-pool amber without a limit: \(cell.timeText)")
    }
}

private func check(_ accounts: [AccountUsage], _ context: String) {
    let forecasts = accounts.poolForecasts(now: now)
    let pool = accounts.poolOutlook(forecasts: forecasts)
    let pooled = accounts.pooledOutlooks(now: now, forecasts: forecasts)
    let snap = snapshot(claude: accounts)
    guard let compact = snap.providers.first, let group = snap.groups.first else {
        expect(false, "\(context) no Claude in the snapshot")
        return
    }
    let members = accounts.poolIndices

    // I1 + I4: every row cell describes its own projection.
    for i in accounts.indices {
        let a = accounts[i]
        let row = group.rows[i]
        let blocked = claudeBlockedBy(noLimit: a.noFiveHourLimit, week: pooled[i].week)
        checkCell(row.fiveHour, pooled[i].fiveHour, "\(context) row \(i) 5h", inPool: a.inPool,
                  blockedBy: blocked, noLimit: a.noFiveHourLimit)
        checkCell(row.week, pooled[i].week, "\(context) row \(i) week", inPool: a.inPool)
        expect(row.month.kind == .blank, "\(context) row \(i) has a month")
        if let blocked {
            expect(blocked == "wk lim" && pooled[i].week?.isExhausted == true,
                   "\(context) row \(i) blocked by \(blocked) without an exhausted week")
        }
        if pooled[i].fiveHour?.utilization.rounded() ?? 0 >= 100 {
            expect(row.fiveHour.percentText == "100%", "\(context) row \(i) 5h shows \(row.fiveHour.percentText)")
        }
    }
    if members.contains(where: { accounts[$0].fiveHour?.utilization.rounded() ?? 0 >= 100 }) {
        expect(pool.limitedNow > 0, "\(context) 99.6 not counted as limited")
    }

    // I2: the latest "out …" row cell is the pool's 5h wall.
    // Rows are read as the panel draws them. A row shows its current window, so a member whose window
    // resets before the wall can't name it; a just-refilled window (no reset yet) still can.
    if let five = pool.fiveHour, five.start > now.addingTimeInterval(60),
       pool.nextOut == five, !accounts.poolNoFiveHourLimit {
        let namers = members.filter { i in
            guard let p = pooled[i].fiveHour else { return false }
            return p.resetsAt.map { $0 > five.start } ?? true
        }
        let lines = namers.map { group.rows[$0].fiveHour.timeText }
        let outs = lines.filter { $0.hasPrefix("out") }
        let wall = "out \(whenShort(five.start, now: now))"
        // When a member resets before the wall, the wall can fall in its next window: the rows then
        // read "just reset"/a countdown and "out …", and none can name the wall itself.
        let wallInALaterWindow = members.contains { i in
            pooled[i].fiveHour?.resetsAt.map { $0 <= five.start } ?? false
        }
        if !namers.isEmpty, !wallInALaterWindow {
            expect(outs.contains(wall), "\(context) no 5h row names the pool wall \(wall); rows \(lines)")
        }
        expect(!outs.contains("out now"), "\(context) a row says out now before the wall; rows \(lines)")
        let latest = namers.compactMap { i -> Date? in
            guard let p = pooled[i].fiveHour, !p.isExhausted, claudeBlockedBy(
                noLimit: accounts[i].noFiveHourLimit, week: pooled[i].week) == nil else { return nil }
            return p.exhaustsAt
        }.max()
        expect(latest.map { $0 <= five.start.addingTimeInterval(60) } ?? true,
               "\(context) a row runs out after the wall; rows \(lines)")
    }

    // I2 for a pool that is already limited: every member must say out or blocked right now.
    if let next = pool.nextOut, next.start <= now.addingTimeInterval(60) {
        for i in members {
            let blocked = claudeBlockedBy(noLimit: accounts[i].noFiveHourLimit, week: pooled[i].week)
            let fiveOut = pooled[i].fiveHour?.isExhausted == true || blocked != nil
            let weekOut = pooled[i].week?.isExhausted == true
            expect(fiveOut || weekOut,
                   "\(context) limited now but row \(i) is open: \(group.rows[i].fiveHour.timeText) / \(group.rows[i].week.timeText)")
        }
    }

    // I3 + the event and the subtitle: the pool's wall lights its bar, the right wing and the subtitle,
    // and when there is no wall none of them says there is.
    if let next = pool.nextOut {
        if next == pool.fiveHour, !accounts.poolNoFiveHourLimit, compact.fiveHour.missing == false {
            expect(compact.fiveHour.warns, "\(context) pool names a 5h wall but the 5h bar is calm")
        }
        if next == pool.week, compact.longWindow.missing == false {
            expect(compact.longWindow.warns, "\(context) pool names a week wall but the week bar is calm")
        }
        let wall = ProviderWall(blackout: next)
        let event = snap.compactEvent
        expect(event?.mark == "claude" && event?.providerLabel == "Claude", "\(context) event is not Claude's: \(String(describing: event))")
        expect(event?.text == wall.event(now: now).text, "\(context) event text \(String(describing: event?.text))")
        expect(event?.extraCount == 0, "\(context) extra count \(String(describing: event?.extraCount))")
        expect(group.subtitleWarns, "\(context) subtitle calm beside a wall")
        expect(group.subtitle == wall.subtitle(now: now, out: pool.members > 1 ? "All out" : "Out"),
               "\(context) subtitle \(String(describing: group.subtitle))")
    } else {
        expect(snap.compactEvent == nil, "\(context) event without a wall: \(String(describing: snap.compactEvent))")
        expect(!group.subtitleWarns, "\(context) subtitle amber without a wall")
        expect(!compact.fiveHour.warns && !compact.longWindow.warns, "\(context) a bar is amber without a wall")
        expect(group.subtitle == (pool.limitedNow > 0 ? "\(pool.limitedNow) of \(pool.members) limited" : nil),
               "\(context) calm subtitle \(String(describing: group.subtitle))")
    }

    // I5: accounts outside the pool change neither the pool's subtitle, bars nor event.
    let inPool = accounts.filter { $0.inPool }
    if inPool.count < accounts.count {
        let reduced = snapshot(claude: inPool)
        if inPool.isEmpty {
            expect(compact.dimmed, "\(context) an empty pool is not dimmed")
            expect(snap.compactEvent == nil, "\(context) an empty pool has a wall")
        } else {
            expect(reduced.providers == snap.providers, "\(context) held/unfetched changed the compact")
            expect(reduced.compactEvent == snap.compactEvent, "\(context) held/unfetched changed the event")
            expect(reduced.groups[0].subtitle == group.subtitle && reduced.groups[0].subtitleWarns == group.subtitleWarns,
                   "\(context) held/unfetched changed the subtitle")
        }
        expect(inPool.poolOutlook(now: now).members == pool.members, "\(context) held/unfetched changed the pool size")
    }
}

@Suite struct SurfaceAgreement {
    @Test(arguments: AccountState.allCases) func everySurfaceAgreesAcrossTheMatrix(_ first: AccountState) {
        for second in AccountState.allCases {
            for third in AccountState.allCases {
                let accounts = [account(first, index: 0), account(second, index: 1), account(third, index: 2)]
                check(accounts, "\(first)/\(second)/\(third)")
            }
        }
    }

    @Test(arguments: AccountState.allCases) func eachStateProjectsItsIntendedPace(_ state: AccountState) {
        let a = account(state, index: 0)
        let outlook = a.outlook
        switch state {
        case .slow:
            expectClose(ratePerMinute(outlook.fiveHour), 0.1, "\(state) 5h rate")
            expect(outlook.fiveHour?.exhaustsAt == nil, "\(state) 5h runs out")
            expect(outlook.week?.exhaustsAt == nil, "\(state) week runs out")
        case .fast:
            expectClose(ratePerMinute(outlook.fiveHour), 1, "\(state) 5h rate")
            guard let out = outlook.fiveHour?.exhaustsAt else {
                Issue.record(Comment(rawValue: "\(state) has no 5h exhaustion"))
                return
            }
            expect(abs(out.timeIntervalSince(now + minutes(40))) <= minutes(1),
                   "\(state) 5h out \(out.timeIntervalSince(now) / 60)m")
            expect(outlook.fiveHour?.isExhausted == false, "\(state) already exhausted")
        case .held:
            expect(a.heldBack, "\(state) is not paused")
            expectClose(ratePerMinute(outlook.fiveHour), 1, "\(state) 5h rate")
            expect(outlook.fiveHour?.exhaustsAt != nil, "\(state) does not run out at its own pace")
        case .fiveOut:
            expect(outlook.fiveHour?.isExhausted == true, "\(state) not out")
            expect(outlook.fiveHour?.exhaustsAt == now - hours(1), "\(state) lost its exhaustion time")
        case .weekOut:
            expect(outlook.week?.isExhausted == true, "\(state) week not out")
            expect(outlook.week?.exhaustsAt == now - day, "\(state) lost its week exhaustion time")
            expect(outlook.fiveHour?.exhaustsAt == nil, "\(state) 5h runs out")
        case .weekNearlyOut:
            guard let out = outlook.week?.exhaustsAt else {
                Issue.record(Comment(rawValue: "\(state) week never runs out"))
                return
            }
            expect(out > now && out <= now.addingTimeInterval(hours(2)),
                   "\(state) week out in \(out.timeIntervalSince(now) / 60)m")
        case .noFiveLimit:
            expect(outlook.fiveHour == nil && outlook.week != nil, "\(state) windows wrong")
        case .neverFetched:
            expect(outlook.fiveHour == nil && outlook.week == nil, "\(state) has a projection")
        case .stale:
            expect(outlook.fiveHour?.at == now - hours(2), "\(state) lost its reading time")
            expectClose(ratePerMinute(outlook.fiveHour), 0.1, "\(state) 5h rate")
            expect(outlook.fiveHour?.exhaustsAt == nil, "\(state) runs out before reset")
        case .resetPast:
            expect(outlook.fiveHour?.justReset == true, "\(state) 5h survived its reset")
            expect(outlook.fiveHour?.utilization == 0 && outlook.fiveHour?.projected == 0,
                   "\(state) 5h not zeroed")
            expect(outlook.fiveHour?.resetsAt == nil && outlook.fiveHour?.rate == nil,
                   "\(state) 5h kept stale fields")
            expect(outlook.week?.justReset == false, "\(state) zeroed the week too")
        case .nearFull:
            expect(outlook.fiveHour?.isExhausted == true, "\(state) 99.6 not out")
            expect(outlook.fiveHour?.exhaustsAt == now - minutes(30), "\(state) lost its exhaustion time")
        }
    }

    @Test func aHeldAccountKeepsItsOwnRowButLeavesThePool() {
        var paused = account(.held, index: 1)
        paused.problem = "Signed out"
        let accounts = [account(.fast, index: 0), paused]
        let pooled = accounts.pooledOutlooks(now: now)
        let snap = snapshot(claude: accounts)
        let row = snap.groups[0].rows[1].fiveHour
        #expect(pooled[1].fiveHour?.rate == accounts[1].outlook.fiveHour?.rate)
        #expect(pooled[1].fiveHour?.exhaustsAt == nil)
        #expect(pooled[1].fiveHour?.projected == nil)
        #expect(row.projected == row.solid)
        #expect(!row.warns)
        #expect(row.timeText == "4h")
        #expect(accounts.poolOutlook(now: now).members == 1)
        // One account in the pool, and it is the one running out: the subtitle speaks of a single account.
        #expect(snap.groups[0].subtitle?.hasPrefix("Out in ") == true)
    }

    @Test func anOutOfPoolHighReadingStaysCalm() {
        var a = AccountUsage(id: "a", label: "a", org: "Personal")
        a.capacity = 5
        a.fetchedAt = now
        a.heldBack = true
        a.fiveHour = UsageWindow(utilization: 90, resetsAt: now.addingTimeInterval(hours(4) + minutes(55)))
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: now.addingTimeInterval(6 * day))
        let row = snapshot(claude: [a]).groups[0].rows[0].fiveHour
        #expect(!row.warns)
        #expect(row.projected == row.solid)
        #expect(row.timeText == "4h 55m")
    }

    @Test func aWindowWhoseResetPassedReadsZeroOnEverySurface() {
        let accounts = [account(.resetPast, index: 0)]
        #expect(accounts[0].outlook.fiveHour?.justReset == true)
        let pooled = accounts.pooledOutlooks(now: now)
        #expect(pooled[0].fiveHour?.justReset == true)
        let snap = snapshot(claude: accounts)
        let row = snap.groups[0].rows[0].fiveHour
        #expect(row.percentText == "0%")
        #expect(row.timeText == "just reset")
        #expect(!row.warns)
        #expect(row.solid == 0 && row.projected == 0)
        #expect(snap.providers[0].fiveHour.utilization == 0)
        #expect(accounts.poolOutlook(now: now).fiveHour == nil)
    }

    @Test func aHeldCaptionKeepsTheStaleReason() {
        var a = account(.held, index: 0)
        a.problem = "Offline"
        a.fetchedAt = now.addingTimeInterval(-hours(2))
        #expect(accountCaption(a, identity: "Max 5x", now: now)
                == "Paused · keeping extra usage off · Offline · 2h ago")
        #expect(accountCaption(account(.slow, index: 0), identity: "Max 5x", now: now) == "Max 5x")
    }

    @Test func aHighReadingWithoutPaceIsCalmOnEverySurface() {
        // 90% with no history and no window average to project from: no wall, so no amber anywhere.
        var a = AccountUsage(id: "a", label: "a", org: "Personal")
        a.capacity = 5
        a.fetchedAt = now
        a.fiveHour = UsageWindow(utilization: 90, resetsAt: now.addingTimeInterval(hours(4) + minutes(55)))
        a.sevenDay = UsageWindow(utilization: 5, resetsAt: now.addingTimeInterval(6 * day))
        let snap = snapshot(claude: [a])
        let row = snap.groups[0].rows[0].fiveHour
        #expect(!row.warns)
        #expect(row.timeText == "4h 55m")
        #expect(snap.providers[0].fiveHour.warns == false)
        #expect(snap.providers[0].fiveHour.utilization == 90)
        #expect(snap.compactEvent == nil)
        #expect(snap.groups[0].subtitle == nil)
    }

    @Test func aNoLimitMemberCountsAsZeroInTheCompactFiveHourAverage() {
        // Capacity 20 at 0% and capacity 5 at 10%: the pair's 5h bar sits at 2%, not 10%.
        let snap = snapshot(claude: [account(.slow, index: 0), account(.noFiveLimit, index: 1)])
        #expect(abs(snap.providers[0].fiveHour.utilization - 2) < 0.001)
    }

    @Test func aPoolWithNoFiveHourLimitDrawsAnEmptyTrack() {
        let snap = snapshot(claude: [account(.noFiveLimit, index: 0)])
        #expect(snap.providers[0].fiveHour.noLimit)
        #expect(snap.groups[0].rows[0].fiveHour.kind == .noLimit)
    }

    @Test func aPartialOutageWhileCoveredIsCalm() {
        let snap = snapshot(claude: [account(.fiveOut, index: 0), account(.slow, index: 1)])
        #expect(snap.groups[0].subtitle == "1 of 2 limited")
        #expect(!snap.groups[0].subtitleWarns)
        #expect(snap.compactEvent == nil)
        #expect(!snap.providers[0].fiveHour.warns)
    }

    @Test func aWholePoolOutSaysWhenItIsBack() {
        let snap = snapshot(claude: [account(.fiveOut, index: 0), account(.fiveOut, index: 1)])
        #expect(snap.groups[0].subtitleWarns)
        #expect(snap.groups[0].subtitle == "Back in 2h")
        #expect(snap.compactEvent?.text == "back 2h")
        #expect(snap.providers[0].fiveHour.warns)
    }
}

// MARK: - Go

@Suite struct GoAgreement {
    private func go(_ rolling: UsageWindow?, _ weekly: UsageWindow?, _ monthly: UsageWindow?,
                    label: String = "OpenCode Go", history: [Sample] = []) -> GoAccount {
        var a = GoAccount(id: "go-\(label)", label: label)
        a.rolling = rolling
        a.weekly = weekly
        a.monthly = monthly
        a.fetchedAt = now
        a.history = history
        return a
    }

    /// The rule the provider uses: every fetched key needs a next stretch, and they must overlap.
    private func poolBlackout(_ accounts: [GoAccount]) -> Blackout? {
        let members = accounts.filter { $0.fetchedAt != nil }
        let stretches = members.compactMap { $0.outlook.nextOut(now: now) }
        guard !members.isEmpty, stretches.count == members.count else { return nil }
        let start = stretches.map(\.start).max()!
        let end = stretches.compactMap(\.end).min()
        guard end.map({ $0 > start }) ?? true else { return nil }
        return Blackout(start: start, end: end)
    }

    /// Every Go surface reads the same walls, measured from the same `now`. One key keeps its own
    /// headline; several keys share a wall only when every fetched key is out at once.
    private func checkAgreement(_ accounts: [GoAccount], _ tag: String) {
        let snap = snapshot(go: accounts)
        let compact = snap.providers[0]
        let group = snap.groups[0]
        let amber = compact.fiveHour.warns || compact.longWindow.warns
        expect(amber == (snap.compactEvent != nil), "\(tag) compact amber \(amber) vs event \(String(describing: snap.compactEvent))")
        expect(group.subtitleWarns == (snap.compactEvent != nil), "\(tag) subtitle vs event")

        let members = accounts.filter { $0.fetchedAt != nil }
        let walls: [ProviderWall]
        let expectedSubtitle: String?
        if accounts.count == 1 {
            walls = accounts.compactMap { $0.outlook.nextOut(now: now) }.map { ProviderWall(blackout: $0) }
            expectedSubtitle = walls.soonest(now: now)?.subtitle(now: now)
        } else if let blackout = poolBlackout(accounts) {
            let wall = ProviderWall(blackout: blackout)
            walls = [wall]
            expectedSubtitle = wall.subtitle(now: now, out: members.count > 1 ? "All out" : "Out")
        } else {
            walls = []
            let outNow = members.filter {
                $0.outlook.nextOut(now: now).map { $0.start <= now.addingTimeInterval(60) } ?? false
            }.count
            expectedSubtitle = outNow > 0 ? "\(outNow) of \(members.count) limited" : nil
        }
        if let soonest = walls.soonest(now: now) {
            expect(snap.compactEvent?.text == soonest.event(now: now).text, "\(tag) event text \(String(describing: snap.compactEvent?.text))")
            expect(snap.compactEvent?.extraCount == walls.count - 1, "\(tag) extra count")
            if snap.compactEvent != nil && accounts.count > 1 {
                expect(members.allSatisfy { $0.outlook.nextOut(now: now) != nil },
                       "\(tag) pool wall without every member out")
            }
        } else {
            expect(snap.compactEvent == nil, "\(tag) event without a wall")
        }
        expect(group.subtitle == expectedSubtitle,
               "\(tag) subtitle \(String(describing: group.subtitle)) vs \(String(describing: expectedSubtitle))")
        for (i, row) in group.rows.enumerated() {
            let own = accounts[i].outlook.cells(now: now)
            expect(row.fiveHour == own.fiveHour && row.week == own.week && row.month == own.month,
                   "\(tag) row \(i) is not its own cells")
            for (name, cell) in [("5h", row.fiveHour), ("week", row.week), ("month", row.month)] {
                checkWording(cell, "\(tag) row \(i) \(name)")
                // A row's amber is its own key's wall; with one key that is also the provider's wall.
                if cell.warns {
                    expect(accounts[i].outlook.nextOut(now: now) != nil,
                           "\(tag) row \(i) \(name) amber without its own wall")
                    if accounts.count == 1 {
                        expect(snap.compactEvent != nil, "\(tag) row \(i) \(name) amber without an event")
                    }
                }
            }
        }
    }

    @Test func rowCellsUseTheSameFiveMinuteCountdown() {
        let reset = now.addingTimeInterval(hours(4))
        let weekReset = now.addingTimeInterval(6 * day)
        let monthReset = now.addingTimeInterval(20 * day)
        let a = go(UsageWindow(utilization: 30, resetsAt: reset),
                   UsageWindow(utilization: 10, resetsAt: weekReset),
                   UsageWindow(utilization: 5, resetsAt: monthReset),
                   history: samples(at: now, utilization: 30, ratePerMinute: 0.1, resetsAt: reset))
        let row = snapshot(go: [a]).groups[0].rows[0]
        #expect(row.fiveHour.timeText == whenShort(reset, now: now))
        #expect(row.week.timeText == whenShort(weekReset, now: now))
        #expect(row.month.timeText == whenShort(monthReset, now: now))
        #expect([row.fiveHour.timeText, row.week.timeText, row.month.timeText] == ["4h", "6d", "20d"])
        checkAgreement([a], "one steady key")
    }

    @Test func blockedCellsNameTheExhaustedWindowThatResetsLast() {
        let a = go(UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(hours(2)),
                               exhaustedSince: now.addingTimeInterval(-hours(1))),
                   UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(2 * day)),
                   UsageWindow(utilization: 50, resetsAt: now.addingTimeInterval(3 * day)))
        let row = snapshot(go: [a]).groups[0].rows[0]
        #expect(row.fiveHour.warns)
        #expect(row.fiveHour.timeText == "2h")
        #expect(row.week.warns)
        #expect(row.week.timeText == "2d")
        #expect(row.month.timeText == "wk lim")
        #expect(!row.month.warns)
        #expect(row.month.dimmed)
        checkAgreement([a], "two exhausted windows")
    }

    @Test func aNilResetCountsAsTheLastWait() {
        let a = go(UsageWindow(utilization: 100, resetsAt: nil),
                   UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(2 * day)),
                   UsageWindow(utilization: 50, resetsAt: now.addingTimeInterval(3 * day)))
        let allowance = a.outlook
        #expect(allowance.blockedBy(now: now) == [nil, nil, "5h lim"])
        // There is no way back from the 5h window, so there is no end to name.
        #expect(allowance.nextOut(now: now)?.end == nil)
        checkAgreement([a], "nil reset")
    }

    @Test func theExhaustedCellKeepsItsOwnCountdown() {
        let a = go(UsageWindow(utilization: 10, resetsAt: now.addingTimeInterval(hours(4))),
                   UsageWindow(utilization: 100, resetsAt: now.addingTimeInterval(2 * day + hours(3))),
                   UsageWindow(utilization: 50, resetsAt: now.addingTimeInterval(3 * day)))
        let snap = snapshot(go: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.week.warns)
        #expect(row.week.timeText == "2d 3h")
        #expect(row.fiveHour.timeText == "wk lim")
        #expect(row.month.timeText == "wk lim")
        #expect(snap.groups[0].subtitle == "Back in 2d 3h")
        #expect(snap.compactEvent?.text == "back 2d 3h")
        checkAgreement([a], "exhausted week")
    }

    @Test func aResetThatHasPassedReadsZeroEverywhere() {
        let a = go(UsageWindow(utilization: 50, resetsAt: now - hours(1)),
                   UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                   UsageWindow(utilization: 5, resetsAt: now + 20 * day))
        #expect(a.outlook.fiveHour?.justReset == true)
        let snap = snapshot(go: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.fiveHour.percentText == "0%")
        #expect(row.fiveHour.timeText == "just reset")
        #expect(!row.fiveHour.warns)
        #expect(row.fiveHour.solid == 0 && row.fiveHour.projected == 0)
        #expect(snap.providers[0].fiveHour.utilization == 0)
        #expect(snap.providers[0].fiveHour.warns == false)
        #expect(snap.compactEvent == nil)
        checkAgreement([a], "past reset")
    }

    @Test func aStaleWindowWhoseResetPassedIsNoWallAndBlocksNothing() {
        var a = go(UsageWindow(utilization: 100, resetsAt: now - hours(1), exhaustedSince: now - hours(3)),
                   UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                   UsageWindow(utilization: 5, resetsAt: now + 20 * day))
        // Read two hours ago, when the reset was still ahead: the reset has passed since.
        a.fetchedAt = now - hours(2)
        #expect(a.outlook.fiveHour?.justReset == false)
        #expect(wall(a.outlook.fiveHour!, now: now) == nil)
        let snap = snapshot(go: [a])
        let row = snap.groups[0].rows[0]
        #expect(snap.compactEvent == nil)
        #expect(snap.providers[0].fiveHour.warns == false)
        #expect(row.fiveHour.timeText == "just reset")
        #expect(!row.fiveHour.warns)
        // The refilled window must not hold the others shut.
        #expect(row.week.timeText != "5h lim" && row.month.timeText != "5h lim")
        checkAgreement([a], "stale past reset")
    }

    @Test func severalKeysAgreeEvenWhenOneIsAlreadyOut() {
        let out = go(UsageWindow(utilization: 100, resetsAt: now + hours(1)),
                     UsageWindow(utilization: 20, resetsAt: now + 4 * day),
                     UsageWindow(utilization: 10, resetsAt: now + 20 * day), label: "out")
        let calm = go(UsageWindow(utilization: 20, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 10, resetsAt: now + 5 * day),
                      UsageWindow(utilization: 5, resetsAt: now + 20 * day), label: "calm",
                      history: samples(at: now, utilization: 20, ratePerMinute: 0.1, resetsAt: now + hours(4)))
        checkAgreement([out, calm], "one key out")
        let snap = snapshot(go: [out, calm])
        // One key out is not the pool out: the headline stays calm and says how much is limited.
        #expect([out, calm].presentation(now: now)?.walls.isEmpty == true)
        #expect(snap.compactEvent == nil)
        #expect(snap.providers[0].fiveHour == .window(60, warns: false))
        #expect(snap.providers[0].longWindow == .window(15, warns: false))
        #expect(snap.groups[0].subtitle == "1 of 2 limited")
        #expect(!snap.groups[0].subtitleWarns)
    }

    @Test func aWholePoolOutIsBackWhenTheFirstKeyIs() {
        let first = go(UsageWindow(utilization: 100, resetsAt: now + hours(1)),
                       UsageWindow(utilization: 20, resetsAt: now + 4 * day),
                       UsageWindow(utilization: 10, resetsAt: now + 20 * day), label: "first")
        let second = go(UsageWindow(utilization: 100, resetsAt: now + hours(3)),
                        UsageWindow(utilization: 20, resetsAt: now + 4 * day),
                        UsageWindow(utilization: 10, resetsAt: now + 20 * day), label: "second")
        let snap = snapshot(go: [first, second])
        #expect([first, second].presentation(now: now)?.walls.count == 1)
        #expect(snap.compactEvent?.text == "back 1h")
        #expect(snap.compactEvent?.extraCount == 0)
        #expect(snap.groups[0].subtitle == "Back in 1h")
        #expect(snap.groups[0].subtitleWarns)
        checkAgreement([first, second], "both out")
    }

    @Test func keysRunningOutLaterPoolTheirWaitAtTheLatestStart() {
        let reset = now + hours(4)
        let sooner = go(UsageWindow(utilization: 55, resetsAt: reset),
                        UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                        UsageWindow(utilization: 5, resetsAt: now + 20 * day),
                        label: "sooner",
                        history: samples(at: now, utilization: 55, ratePerMinute: 1, resetsAt: reset))
        let later = go(UsageWindow(utilization: 60, resetsAt: reset),
                       UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                       UsageWindow(utilization: 5, resetsAt: now + 20 * day),
                       label: "later",
                       history: samples(at: now, utilization: 60, ratePerMinute: 0.8, resetsAt: reset))
        let snap = snapshot(go: [sooner, later])
        #expect([sooner, later].presentation(now: now)?.walls.count == 1)
        #expect(snap.compactEvent?.text == "out 50m")
        #expect(snap.compactEvent?.extraCount == 0)
        #expect(snap.groups[0].subtitle == "All out in 50m")
        #expect(snap.groups[0].subtitleWarns)
        #expect(snap.providers[0].fiveHour == .window(55, warns: true))
        checkAgreement([sooner, later], "both running out")
    }

    @Test func stretchesThatDoNotOverlapAreNoPoolWall() {
        let reset = now + hours(4)
        let out = go(UsageWindow(utilization: 100, resetsAt: now + hours(1)),
                     UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                     UsageWindow(utilization: 5, resetsAt: now + 20 * day), label: "out")
        let later = go(UsageWindow(utilization: 50, resetsAt: reset),
                       UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                       UsageWindow(utilization: 5, resetsAt: now + 20 * day),
                       label: "later",
                       history: samples(at: now, utilization: 50, ratePerMinute: 0.5, resetsAt: reset))
        let snap = snapshot(go: [out, later])
        #expect([out, later].presentation(now: now)?.walls.isEmpty == true)
        #expect(snap.compactEvent == nil)
        #expect(snap.groups[0].subtitle == "1 of 2 limited")
        #expect(!snap.groups[0].subtitleWarns)
        checkAgreement([out, later], "non-overlapping stretches")
    }

    @Test func pooledBarsAreTheMeanOfTheKeys() {
        let longA = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                       UsageWindow(utilization: 99, resetsAt: now + hours(1)),
                       UsageWindow(utilization: 50, resetsAt: now + hours(1)), label: "a")
        let longB = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                       UsageWindow(utilization: 0, resetsAt: now + 6 * day),
                       UsageWindow(utilization: 0, resetsAt: now + 20 * day), label: "b")
        let snap = snapshot(go: [longA, longB])
        #expect(snap.providers[0].fiveHour == .window(10, warns: false))
        #expect(snap.providers[0].longWindow == .window(49.5, warns: false))
        #expect(snap.compactEvent == nil)
        checkAgreement([longA, longB], "mean bars")
    }

    @Test func aPassedResetCountsAsZeroInThePooledMean() {
        var stale = go(UsageWindow(utilization: 50, resetsAt: now - hours(1)),
                       UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                       UsageWindow(utilization: 5, resetsAt: now + 20 * day), label: "stale")
        stale.fetchedAt = now - hours(2)
        let live = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                      UsageWindow(utilization: 5, resetsAt: now + 20 * day), label: "live")
        let snap = snapshot(go: [stale, live])
        #expect(snap.providers[0].fiveHour == .window(5, warns: false))
        #expect(snap.providers[0].longWindow == .window(10, warns: false))
        checkAgreement([stale, live], "passed reset in mean")
    }

    @Test func aNeverFetchedSecondKeyIsListedButNotInThePool() {
        let live = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                      UsageWindow(utilization: 5, resetsAt: now + 20 * day))
        var pending = go(nil, nil, nil)
        pending.fetchedAt = nil
        let snap = snapshot(go: [live, pending])
        let group = snap.groups[0]
        #expect(group.rows.count == 2)
        #expect(group.rows[1].fiveHour.kind == .missing)
        #expect(group.rows[1].week.kind == .missing)
        #expect(group.rows[1].month.kind == .missing)
        // The mean is only over the fetched key: the pending one neither dilutes nor darkens the pool.
        #expect(snap.providers[0].fiveHour == .window(10, warns: false))
        #expect(snap.providers[0].longWindow == .window(10, warns: false))
        #expect(snap.compactEvent == nil)
        #expect(group.subtitle == nil)
        #expect(!group.subtitleWarns)
        checkAgreement([live, pending], "second key never fetched")
    }

    @Test func pooledKeysAreNumberedUnlessTheyHaveACustomName() {
        let rolling = UsageWindow(utilization: 10, resetsAt: now + hours(4))
        let weekly = UsageWindow(utilization: 5, resetsAt: now + 6 * day)
        let monthly = UsageWindow(utilization: 2, resetsAt: now + 20 * day)
        let first = go(rolling, weekly, monthly)
        let second = go(rolling, weekly, monthly)
        #expect(snapshot(go: [first, second]).groups[0].rows.map(\.label) == ["Account 1", "Account 2"])

        let custom = go(rolling, weekly, monthly, label: "team-key")
        let rows = snapshot(go: [custom, second]).groups[0].rows
        #expect(rows.map(\.label) == ["team-key", "Account 2"])
        #expect(rows.map(\.caption) == [nil, nil])
        #expect(rows.allSatisfy { !$0.captionWarns })

        var stale = go(rolling, weekly, monthly)
        stale.problem = "Offline"
        stale.fetchedAt = now - hours(2)
        let staleRow = snapshot(go: [stale, second]).groups[0].rows[0]
        #expect(staleRow.label == "Account 1")
        #expect(staleRow.caption == "Offline · 2h ago")
        #expect(staleRow.captionWarns)
    }

    @Test func theLongBarIsTheTighterOfWeekAndMonth() {
        // Late in each window, so the average pace is too slow to run out before it resets.
        let calm = go(UsageWindow(utilization: 10, resetsAt: now + hours(1)),
                      UsageWindow(utilization: 30, resetsAt: now + day),
                      UsageWindow(utilization: 60, resetsAt: now + 5 * day))
        #expect(snapshot(go: [calm]).providers[0].longWindow == .window(60, warns: false))

        let monthOut = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                          UsageWindow(utilization: 30, resetsAt: now + 6 * day),
                          UsageWindow(utilization: 100, resetsAt: now + 20 * day))
        let snap = snapshot(go: [monthOut])
        #expect(snap.providers[0].longWindow == .window(100, warns: true))
        // The month is out, so the 5h and week cells are held shut by it rather than lit themselves.
        #expect(snap.providers[0].fiveHour.warns == false)
        #expect(snap.groups[0].rows[0].fiveHour.timeText == "mo lim")
        #expect(snap.groups[0].rows[0].week.timeText == "mo lim")
    }

    @Test func aRunningOutKeyNamesWhenItWillBeOut() {
        let reset = now + hours(4)
        let a = go(UsageWindow(utilization: 55, resetsAt: reset),
                   UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                   UsageWindow(utilization: 5, resetsAt: now + 20 * day),
                   history: samples(at: now, utilization: 55, ratePerMinute: 1, resetsAt: reset))
        let snap = snapshot(go: [a])
        #expect(snap.groups[0].rows[0].fiveHour.timeText == "out 45m")
        #expect(snap.groups[0].rows[0].fiveHour.warns)
        #expect(snap.groups[0].rows[0].fiveHour.projected >= 100)
        #expect(snap.groups[0].subtitle == "Out in 45m")
        #expect(snap.compactEvent?.text == "out 45m")
        #expect(snap.providers[0].fiveHour == .window(55, warns: true))
        checkAgreement([a], "running out")
    }

    @Test func theDefaultKeyIsNamedForWhatItCovers() {
        let defaultKey = go(UsageWindow(utilization: 10, resetsAt: now + hours(4)), nil, nil)
        let row = snapshot(go: [defaultKey]).groups[0].rows[0]
        #expect(row.label == "All models")
        #expect(row.caption == "Go")
        #expect(!row.captionWarns)
        // A key with no weekly or monthly reading still has the columns, empty.
        #expect(row.week.kind == .missing && row.month.kind == .missing)

        var named = go(nil, nil, nil, label: "team-key")
        named.fetchedAt = nil
        named.problem = "Offline"
        let namedRow = snapshot(go: [named]).groups[0].rows[0]
        #expect(namedRow.label == "team-key")
        #expect(namedRow.caption == "Offline")
        #expect(namedRow.captionWarns)
    }

    @Test func oldGoSnapshotsStillDecode() throws {
        let json = #"{"id":"go","label":"OpenCode Go"}"#
        let a = try JSONDecoder().decode(GoAccount.self, from: Data(json.utf8))
        #expect(a.history.isEmpty)
        #expect(a.rolling == nil)
    }
}

// MARK: - Codex

@Suite struct CodexAgreement {
    private func codex(_ five: UsageWindow?, _ week: UsageWindow?, email: String? = "dev@example.com",
                       plan: String? = "Plus", history: [Sample] = []) -> CodexAccount {
        var a = CodexAccount(id: "acct", label: "Codex")
        a.email = email
        a.plan = plan
        a.fiveHour = five
        a.sevenDay = week
        a.fetchedAt = now
        a.history = history
        return a
    }

    @Test func aCalmLoginShowsItsReadingsAndNoWall() {
        let a = codex(UsageWindow(utilization: 20, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 10, resetsAt: now + 6 * day))
        let snap = snapshot(codex: [a])
        let group = snap.groups[0]
        #expect(group.id == "codex" && group.mark == "openai" && group.name == "Codex")
        #expect(group.rows[0].label == "dev@example.com")
        #expect(group.rows[0].caption == "Plus")
        #expect(!group.rows[0].captionWarns)
        #expect(group.rows[0].fiveHour.percentText == "20%")
        #expect(group.rows[0].fiveHour.timeText == "4h")
        #expect(group.rows[0].week.timeText == "6d")
        #expect(group.rows[0].month.kind == .blank)
        #expect(group.subtitle == nil && !group.subtitleWarns)
        #expect(snap.compactEvent == nil)
        #expect(snap.providers[0].fiveHour == .window(20, warns: false))
        #expect(snap.providers[0].longWindow == .window(10, warns: false))
    }

    @Test func anExhaustedWeekHoldsTheFiveHourWindowShut() {
        let a = codex(UsageWindow(utilization: 10, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 100, resetsAt: now + 2 * day + hours(3)))
        let snap = snapshot(codex: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.fiveHour.timeText == "wk lim")
        #expect(row.fiveHour.dimmed && !row.fiveHour.warns)
        #expect(row.week.warns)
        #expect(row.week.timeText == "2d 3h")
        #expect(snap.groups[0].subtitle == "Back in 2d 3h")
        #expect(snap.groups[0].subtitleWarns)
        #expect(snap.compactEvent?.text == "back 2d 3h")
        #expect(snap.compactEvent?.mark == "openai")
        #expect(snap.providers[0].fiveHour.warns == false)
        #expect(snap.providers[0].longWindow == .window(100, warns: true))
    }

    @Test func anExhaustedFiveHourWindowHoldsTheWeekShut() {
        let a = codex(UsageWindow(utilization: 100, resetsAt: now + hours(2), exhaustedSince: now - hours(1)),
                      UsageWindow(utilization: 50, resetsAt: now + 6 * day))
        let snap = snapshot(codex: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.week.timeText == "5h lim")
        #expect(row.week.dimmed && !row.week.warns)
        #expect(row.fiveHour.warns)
        #expect(row.fiveHour.timeText == "2h")
        #expect(snap.groups[0].subtitle == "Back in 2h")
        #expect(snap.compactEvent?.text == "back 2h")
        #expect(snap.providers[0].fiveHour == .window(100, warns: true))
        #expect(snap.providers[0].longWindow.warns == false)
    }

    @Test func whenBothAreOutItIsBackWhenTheLastOneIs() {
        let a = codex(UsageWindow(utilization: 100, resetsAt: now + hours(2)),
                      UsageWindow(utilization: 100, resetsAt: now + 6 * day))
        let snap = snapshot(codex: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.fiveHour.warns && row.week.warns)
        #expect(row.fiveHour.timeText == "2h" && row.week.timeText == "6d")
        #expect(snap.compactEvent?.text == "back 6d")
        #expect(snap.groups[0].subtitle == "Back in 6d")
        #expect(snap.compactEvent?.extraCount == 0)
    }

    @Test func aWindowRunningOutNamesWhenAndGhostsPastTheLimit() {
        let reset = now + hours(4)
        let a = codex(UsageWindow(utilization: 55, resetsAt: reset),
                      UsageWindow(utilization: 10, resetsAt: now + 6 * day),
                      history: samples(at: now, utilization: 55, ratePerMinute: 1, resetsAt: reset))
        let snap = snapshot(codex: [a])
        let cell = snap.groups[0].rows[0].fiveHour
        #expect(cell.timeText == "out 45m")
        #expect(cell.warns)
        #expect(cell.projected >= 100)
        #expect(cell.solid == 55)
        #expect(snap.groups[0].subtitle == "Out in 45m")
        #expect(snap.compactEvent?.text == "out 45m")
        #expect(snap.providers[0].fiveHour == .window(55, warns: true))
    }

    @Test func aStaleProblemReplacesThePlanInAmber() {
        var a = codex(UsageWindow(utilization: 20, resetsAt: now + hours(4)),
                      UsageWindow(utilization: 10, resetsAt: now + 6 * day))
        a.problem = "Signed out"
        // Fresh numbers beside a failed poll are not worth flagging.
        #expect(snapshot(codex: [a]).groups[0].rows[0].caption == "Plus")
        a.fetchedAt = now - hours(2)
        let row = snapshot(codex: [a]).groups[0].rows[0]
        #expect(row.caption == "Signed out · 2h ago")
        #expect(row.captionWarns)
    }

    @Test func aLoginNeverReadShowsMissingCells() {
        var a = CodexAccount(id: "acct", label: "Codex")
        a.problem = "Signed out"
        let snap = snapshot(codex: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.label == "Codex")
        #expect(row.caption == "Signed out")
        #expect(row.fiveHour.kind == .missing && row.week.kind == .missing && row.month.kind == .blank)
        #expect(snap.providers[0].dimmed)
        #expect(snap.providers[0].fiveHour.missing)
    }

    @Test func aUsageResponseIsReadAsUsedPercentWithUnixResets() throws {
        let body = """
        {"email":"dev@example.com","plan_type":"plus","rate_limit":{
          "primary_window":{"used_percent":12.5,"limit_window_seconds":18000,"reset_at":1800003600},
          "secondary_window":{"used_percent":40,"limit_window_seconds":604800,"reset_at":1800500000}}}
        """
        let read = try #require(CodexAccount(id: "acct", label: "Codex").applying(Data(body.utf8), at: now))
        #expect(read.fiveHour?.utilization == 12.5)
        #expect(read.fiveHour?.resetsAt == Date(timeIntervalSince1970: 1_800_003_600))
        #expect(read.sevenDay?.utilization == 40)
        #expect(read.sevenDay?.resetsAt == Date(timeIntervalSince1970: 1_800_500_000))
        #expect(read.email == "dev@example.com")
        #expect(read.plan == "Plus")
        #expect(read.fetchedAt == now)
        #expect(read.history.count == 1)
        #expect(CodexAccount(id: "acct", label: "Codex").applying(Data("[1]".utf8), at: now) == nil)
    }

    @Test func anExhaustionSightingSurvivesTheNextPoll() throws {
        let body = #"{"rate_limit":{"primary_window":{"used_percent":100,"reset_at":1800003600}}}"#
        let first = try #require(CodexAccount(id: "acct", label: "Codex")
            .applying(Data(body.utf8), at: now - hours(1)))
        let second = try #require(first.applying(Data(body.utf8), at: now))
        #expect(second.fiveHour?.exhaustedSince == now - hours(1))
        #expect(second.history.count == 2)
    }

    @Test func plansAreNamedForDisplay() {
        #expect(["plus", "pro", "team", "enterprise", "free", "edu"].map(CodexPlan.display)
                == ["Plus", "Pro", "Team", "Enterprise", "Free", "Edu"])
    }

    @Test func oldCodexSnapshotsStillDecode() throws {
        let a = try JSONDecoder().decode(CodexAccount.self, from: Data(#"{"id":"x","label":"Codex"}"#.utf8))
        #expect(a.history.isEmpty && a.fiveHour == nil && a.plan == nil)
    }
}

// MARK: - Antigravity

@Suite struct AntigravityAgreement {
    private let email = "isaac.scarrott11@gmail.com"

    private func group(_ id: String, five: UsageWindow?, week: UsageWindow?,
                       history: [Sample] = []) -> AntigravityGroup {
        var g = AntigravityGroup(id: id)
        g.fiveHour = five
        g.sevenDay = week
        g.history = history
        return g
    }

    private func gemini(five: UsageWindow? = nil, week: UsageWindow? = nil) -> AntigravityGroup {
        group("Gemini Models",
              five: five ?? UsageWindow(utilization: 10, resetsAt: now + hours(4)),
              week: week ?? UsageWindow(utilization: 5, resetsAt: now + 6 * day))
    }

    private func claudeGPT(five: UsageWindow? = nil, week: UsageWindow? = nil) -> AntigravityGroup {
        group("Claude and GPT models",
              five: five ?? UsageWindow(utilization: 0, resetsAt: nil),
              week: week ?? UsageWindow(utilization: 0, resetsAt: nil))
    }

    private func account(_ groups: [AntigravityGroup]) -> AntigravityAccount {
        var a = AntigravityAccount(id: email, email: email)
        a.groups = groups
        a.fetchedAt = now
        return a
    }

    @Test func remainingBecomesUsedAndNamesAreNormalised() throws {
        // The shape `agy usage --json` prints: what is left, a missing reset when nothing is used.
        let output = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.25,"reset_time":"2026-12-23T14:35:24Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.9948269128799438,"reset_time":"2026-12-18T17:26:16Z"}]},
          {"name":"Claude and GPT models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1},
            {"id":"3p-5h","window":"5h","remaining_fraction":0}]}]}}}
        """
        let groups = try #require(AntigravityAccount.parseGroups(from: Data(output.utf8), previous: [], at: now))
        #expect(groups.map(\.name) == ["Gemini Models", "Claude & GPT"])
        #expect(groups.map(\.shortName) == ["Gemini", "Claude & GPT"])
        #expect(groups[0].sevenDay?.utilization == 75)
        #expect(abs((groups[0].fiveHour?.utilization ?? -1) - 0.5173087120) < 1e-6)
        #expect(groups[0].sevenDay?.resetsAt == parseISODate("2026-12-23T14:35:24Z"))
        #expect(groups[1].sevenDay?.utilization == 0)
        #expect(groups[1].sevenDay?.resetsAt == nil)
        #expect(groups[1].fiveHour?.utilization == 100)
        #expect(groups[1].fiveHour?.resetsAt == nil)
        #expect(AntigravityAccount.parseGroups(from: Data("{}".utf8), previous: [], at: now) == nil)
    }

    @Test func remainingOutOfRangeIsClamped() throws {
        let output = #"{"command":{"data":{"groups":[{"name":"X models","buckets":[{"window":"5h","remaining_fraction":1.4},{"window":"weekly","remaining_fraction":-0.2}]}]}}}"#
        let g = try #require(AntigravityAccount.parseGroups(from: Data(output.utf8), previous: [], at: now)).first
        #expect(g?.fiveHour?.utilization == 0)
        #expect(g?.sevenDay?.utilization == 100)
        // An unfamiliar group is named for its first word.
        #expect(g?.shortName == "X")
    }

    @Test func historyAndExhaustionCarryAcrossRefreshes() throws {
        let output = #"{"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":0,"reset_time":"2026-12-18T17:26:16Z"}]}]}}}"#
        let first = try #require(AntigravityAccount.parseGroups(from: Data(output.utf8), previous: [], at: now - hours(1)))
        let second = try #require(AntigravityAccount.parseGroups(from: Data(output.utf8), previous: first, at: now))
        #expect(second[0].history.count == 2)
        #expect(second[0].fiveHour?.exhaustedSince == now - hours(1))
    }

    @Test func aPartialGeminiOutageNamesGeminiAndKeepsTheRestCalm() {
        let weekReset = now + 5 * day + hours(3)
        let a = account([
            gemini(week: UsageWindow(utilization: 100, resetsAt: weekReset, exhaustedSince: now - day)),
            claudeGPT(),
        ])
        let snap = snapshot(antigravity: [a])
        let group = snap.groups[0]
        #expect(group.id == "antigravity" && group.mark == "antigravity" && group.name == "Antigravity")
        #expect(snap.compactEvent?.text == "Gemini back 5d 3h")
        #expect(snap.compactEvent?.mark == "antigravity")
        #expect(snap.compactEvent?.extraCount == 0)
        #expect(group.subtitle == "Gemini back 5d 3h")
        #expect(group.subtitleWarns)
        #expect(group.rows.map(\.label) == ["Gemini Models", "Claude & GPT"])
        // Gemini's 5h window is held shut by its week; Claude & GPT is untouched.
        let geminiRow = group.rows[0], otherRow = group.rows[1]
        #expect(geminiRow.week.warns && geminiRow.week.timeText == "5d 3h")
        #expect(geminiRow.fiveHour.timeText == "wk lim" && !geminiRow.fiveHour.warns)
        #expect(geminiRow.month.kind == .blank)
        #expect(!otherRow.fiveHour.warns && !otherRow.week.warns)
        #expect(otherRow.week.percentText == "0%")
        // The compact bars show the tightest group: the week is out, the 5h is not.
        #expect(snap.providers[0].longWindow == .window(100, warns: true))
        #expect(snap.providers[0].fiveHour.warns == false)
    }

    @Test func aGroupRunningOutIsNamedBeforeItIs() throws {
        // 80% of the week gone with three days left: the pace runs out a day from now.
        let g = gemini(week: UsageWindow(utilization: 80, resetsAt: now + 3 * day))
        let a = account([g, claudeGPT()])
        let out = try #require(a.outlooks()[0].week?.exhaustsAt)
        let snap = snapshot(antigravity: [a])
        #expect(snap.compactEvent?.text == "Gemini out \(whenShort(out, now: now))")
        #expect(snap.groups[0].subtitle == snap.compactEvent?.text)
        #expect(snap.groups[0].rows[0].week.timeText == "out \(whenShort(out, now: now))")
        #expect(snap.groups[0].rows[0].week.warns)
        #expect(snap.groups[0].rows[1].week.warns == false)
        #expect(snap.providers[0].longWindow == .window(80, warns: true))
    }

    @Test func bothGroupsOutTogetherIsOneUnnamedOutage() {
        let out = UsageWindow(utilization: 100, resetsAt: now + hours(3), exhaustedSince: now - hours(1))
        let a = account([gemini(five: out), claudeGPT(five: out)])
        let snap = snapshot(antigravity: [a])
        #expect(snap.compactEvent?.text == "back 3h")
        #expect(snap.compactEvent?.extraCount == 0)
        #expect(snap.groups[0].subtitle == "Back in 3h")
        #expect(snap.providers[0].fiveHour == .window(100, warns: true))
    }

    @Test func groupsOutAtDifferentTimesAreEachNamedAndRanked() {
        let a = account([
            gemini(five: UsageWindow(utilization: 100, resetsAt: now + hours(3), exhaustedSince: now - hours(1))),
            claudeGPT(five: UsageWindow(utilization: 100, resetsAt: now + hours(1), exhaustedSince: now - hours(2))),
        ])
        let snap = snapshot(antigravity: [a])
        // The nearest change of state first: Claude & GPT is back in an hour.
        #expect(snap.compactEvent?.text == "Claude & GPT back 1h")
        #expect(snap.compactEvent?.extraCount == 1)
        #expect(snap.groups[0].subtitle == "Claude & GPT back 1h")
    }

    @Test func aCalmAccountShowsItsShortEmailAndNoWall() {
        let snap = snapshot(antigravity: [account([gemini(), claudeGPT()])])
        #expect(snap.groups[0].subtitle == "isaac.scarrott11")
        #expect(!snap.groups[0].subtitleWarns)
        #expect(snap.compactEvent == nil)
        #expect(snap.groups[0].rows.allSatisfy { $0.caption == nil })
        #expect(snap.providers[0].fiveHour == .window(10, warns: false))
        #expect(snap.providers[0].longWindow == .window(5, warns: false))
    }

    @Test func severalAccountsAreToldApartOnTheirRows() {
        var other = AntigravityAccount(id: "second@example.com", email: "second@example.com")
        other.groups = [gemini()]
        other.fetchedAt = now
        let snap = snapshot(antigravity: [account([gemini()]), other])
        #expect(snap.groups[0].subtitle == nil)
        #expect(snap.groups[0].rows.map(\.caption) == ["isaac.scarrott11", "second"])
    }

    @Test func anAccountWithNoGroupsShowsItsProblem() {
        var a = AntigravityAccount(id: email, email: email)
        a.problem = "Signed out"
        let snap = snapshot(antigravity: [a])
        let row = snap.groups[0].rows[0]
        #expect(row.label == "isaac.scarrott11")
        #expect(row.caption == "Signed out")
        #expect(row.captionWarns)
        #expect(row.fiveHour.kind == .missing && row.week.kind == .missing && row.month.kind == .blank)
        #expect(snap.providers[0].dimmed)
        #expect(snap.providers[0].fiveHour.missing && snap.providers[0].longWindow.missing)
    }

    @Test func theTightestGroupSetsEachBar() {
        // Late in each window, so the average pace is slow enough that nothing runs out before it resets.
        let a = account([
            gemini(five: UsageWindow(utilization: 30, resetsAt: now + hours(1)),
                   week: UsageWindow(utilization: 20, resetsAt: now + day)),
            claudeGPT(five: UsageWindow(utilization: 50, resetsAt: now + hours(1)),
                      week: UsageWindow(utilization: 40, resetsAt: now + day)),
        ])
        let snap = snapshot(antigravity: [a])
        #expect(snap.providers[0].fiveHour == .window(50, warns: false))
        #expect(snap.providers[0].longWindow == .window(40, warns: false))
    }

    @Test func namesAreNormalised() {
        #expect(AntigravityGroup.names(for: "Claude and GPT models") == ("Claude & GPT", "Claude & GPT"))
        #expect(AntigravityGroup.names(for: "Gemini Models") == ("Gemini Models", "Gemini"))
        #expect(AntigravityGroup.names(for: "Other Things") == ("Other Things", "Other"))
    }

    @Test func oldAntigravitySnapshotsStillDecode() throws {
        let a = try JSONDecoder().decode(AntigravityAccount.self, from: Data(#"{"id":"x"}"#.utf8))
        #expect(a.groups.isEmpty && a.email == nil)
    }
}

// MARK: - Compact event

@Suite struct CompactEventRankingTests {
    private func stub(_ id: String, walls: [ProviderWall]) -> ProviderPresentation {
        ProviderPresentation(
            compact: CompactProvider(id: id, name: id.capitalized, mark: id, fiveHour: .unread,
                                     longWindow: .unread, dimmed: false),
            walls: walls,
            group: ExpandedGroup(id: id, mark: id, name: id.capitalized, subtitle: nil, subtitleWarns: false, rows: [])
        )
    }

    private func upcoming(in seconds: TimeInterval, until: TimeInterval = 86_400, prefix: String = "") -> ProviderWall {
        ProviderWall(prefix: prefix, blackout: Blackout(start: now + seconds, end: now + seconds + until))
    }

    private func ongoing(endingIn seconds: TimeInterval?, prefix: String = "") -> ProviderWall {
        ProviderWall(prefix: prefix, blackout: Blackout(start: now - hours(1), end: seconds.map { now + $0 }))
    }

    private func event(_ presentations: [ProviderPresentation]) -> CompactEvent? {
        NotchSnapshot(presentations, now: now).compactEvent
    }

    @Test func noWallsMeansNoEvent() {
        #expect(event([stub("claude", walls: []), stub("go", walls: [])]) == nil)
        #expect(event([]) == nil)
    }

    @Test func anIncomingWallBeatsALaterRecovery() {
        let e = event([stub("claude", walls: [ongoing(endingIn: hours(2))]),
                       stub("go", walls: [upcoming(in: minutes(40))])])
        #expect(e?.text == "out 40m")
        #expect(e?.mark == "go")
        #expect(e?.providerLabel == "Go")
        #expect(e?.extraCount == 1)
    }

    @Test func aNearerRecoveryBeatsALaterWall() {
        let e = event([stub("claude", walls: [upcoming(in: hours(2))]),
                       stub("go", walls: [ongoing(endingIn: hours(1))])])
        #expect(e?.text == "back 1h")
        #expect(e?.mark == "go")
        #expect(e?.extraCount == 1)
    }

    @Test func onATieTheIncomingWallWins() {
        let e = event([stub("claude", walls: [ongoing(endingIn: hours(1))]),
                       stub("codex", walls: [upcoming(in: hours(1))])])
        #expect(e?.text == "out 1h")
        #expect(e?.mark == "codex")
        // And the order they are listed in does not matter.
        let flipped = event([stub("codex", walls: [upcoming(in: hours(1))]),
                             stub("claude", walls: [ongoing(endingIn: hours(1))])])
        #expect(flipped == e)
    }

    @Test func anOutageWithNoWayBackSortsLast() {
        let e = event([stub("claude", walls: [ongoing(endingIn: nil)]),
                       stub("go", walls: [ongoing(endingIn: day * 3)])])
        #expect(e?.text == "back 3d")
        #expect(e?.mark == "go")
        let alone = event([stub("claude", walls: [ongoing(endingIn: nil)])])
        #expect(alone?.text == "out")
        #expect(alone?.extraCount == 0)
    }

    @Test func aWallStartingWithinAMinuteHasStarted() {
        let wall = ProviderWall(blackout: Blackout(start: now + 45, end: now + hours(2)))
        #expect(event([stub("go", walls: [wall])])?.text == "back 2h")
        let later = ProviderWall(blackout: Blackout(start: now + 90, end: now + hours(2)))
        #expect(event([stub("go", walls: [later])])?.text == "out now")
    }

    @Test func aRecoveryThatHasPassedJustSaysOut() {
        let wall = ProviderWall(blackout: Blackout(start: now - hours(2), end: now - 10))
        #expect(event([stub("go", walls: [wall])])?.text == "out")
    }

    @Test func extraCountIsEveryOtherWallAcrossProviders() {
        let e = event([
            stub("claude", walls: [upcoming(in: hours(1))]),
            stub("codex", walls: [upcoming(in: hours(2))]),
            stub("antigravity", walls: [upcoming(in: hours(3), prefix: "Gemini "),
                                        ongoing(endingIn: hours(4), prefix: "Claude & GPT ")]),
            stub("go", walls: []),
        ])
        #expect(e?.text == "out 1h")
        #expect(e?.extraCount == 3)
    }

    @Test func namedWallsKeepTheirName() {
        let e = event([stub("antigravity", walls: [upcoming(in: hours(6), prefix: "Gemini ")])])
        #expect(e?.text == "Gemini out 6h")
        let back = event([stub("antigravity", walls: [ongoing(endingIn: 5 * day + hours(3), prefix: "Gemini ")])])
        #expect(back?.text == "Gemini back 5d 3h")
    }

    @Test func subtitlesReadAsSentencesWhereTheColumnHasRoom() {
        #expect(upcoming(in: minutes(45)).subtitle(now: now) == "Out in 45m")
        #expect(upcoming(in: minutes(45)).subtitle(now: now, out: "All out") == "All out in 45m")
        #expect(ongoing(endingIn: 2 * day + hours(3)).subtitle(now: now) == "Back in 2d 3h")
        #expect(ongoing(endingIn: nil).subtitle(now: now) == "Out")
        #expect(ongoing(endingIn: nil).subtitle(now: now, out: "All out") == "All out")
        #expect(upcoming(in: hours(6), prefix: "Gemini ").subtitle(now: now) == "Gemini out 6h")
    }
}

// MARK: - Snapshot, time and polling

@Suite struct SnapshotAndTime {
    @Test func providersAppearInFixedOrderAndOmitEmptyOnes() {
        var codexAccount = CodexAccount(id: "c", label: "Codex")
        codexAccount.fetchedAt = now
        var agy = AntigravityAccount(id: "a", email: nil)
        agy.fetchedAt = now
        var goKey = GoAccount(id: "g", label: "OpenCode Go")
        goKey.fetchedAt = now
        let all = snapshot(claude: [account(.slow, index: 0)], codex: [codexAccount], antigravity: [agy], go: [goKey])
        #expect(all.providers.map(\.id) == ["claude", "codex", "antigravity", "go"])
        #expect(all.groups.map(\.id) == ["claude", "codex", "antigravity", "go"])
        #expect(all.providers.map(\.mark) == ["claude", "openai", "antigravity", "opencode"])
        let some = snapshot(codex: [codexAccount], go: [goKey])
        #expect(some.providers.map(\.id) == ["codex", "go"])
        #expect(snapshot().isEmpty)
    }

    @Test func theEarliestChangeOfStateWinsAcrossRealProviders() {
        let goOut = GoAccount.out(now: now, endingIn: hours(2))
        var codexAccount = CodexAccount(id: "c", label: "Codex")
        codexAccount.fetchedAt = now
        codexAccount.fiveHour = UsageWindow(utilization: 100, resetsAt: now + hours(1), exhaustedSince: now - hours(1))
        codexAccount.sevenDay = UsageWindow(utilization: 5, resetsAt: now + 6 * day)
        let snap = snapshot(codex: [codexAccount], go: [goOut])
        #expect(snap.compactEvent?.text == "back 1h")
        #expect(snap.compactEvent?.mark == "openai")
        #expect(snap.compactEvent?.extraCount == 1)
    }

    @Test func whenShortIsTightAndNeverNegative() {
        func short(_ seconds: TimeInterval) -> String { whenShort(now + seconds, now: now) }
        #expect(short(2 * day + hours(4)) == "2d 4h")
        #expect(short(2 * day) == "2d")
        #expect(short(hours(4) + minutes(35)) == "4h 35m")
        #expect(short(hours(6)) == "6h")
        #expect(short(minutes(45)) == "45m")
        // Rounded to five minutes.
        #expect(short(minutes(47)) == "45m")
        #expect(short(minutes(48)) == "50m")
        #expect(short(0) == "now")
        #expect(short(30) == "now")
        #expect(short(-hours(3)) == "now")
        #expect(!short(minutes(45)).contains("in "))
    }

    @Test func pollingNeverGoesFasterThanFiveMinutes() {
        let fresh = PollSchedule()
        for _ in 0..<50 {
            let ok = PollSchedule.reschedule(fresh, after: .ok, now: now)
            #expect(ok.nextAttempt.timeIntervalSince(now) >= 5 * 60)
            #expect(ok.backoff == 0)
        }
    }

    @Test func aRateLimitBacksOffToHalfAnHourAndHonoursRetryAfter() {
        var schedule = PollSchedule()
        var waits: [TimeInterval] = []
        for _ in 0..<6 {
            schedule = PollSchedule.reschedule(schedule, after: .rateLimited(retryAfter: nil), now: now)
            waits.append(schedule.backoff)
        }
        #expect(waits == [300, 600, 1200, 1800, 1800, 1800])
        let told = PollSchedule.reschedule(PollSchedule(), after: .rateLimited(retryAfter: 3600), now: now)
        #expect(told.nextAttempt.timeIntervalSince(now) >= 3600)
        let recovered = PollSchedule.reschedule(schedule, after: .ok, now: now)
        #expect(recovered.backoff == 0)
    }

    @Test func aFailureRetriesWithinTheMinuteAndKeepsItsBackoff() {
        var limited = PollSchedule()
        limited = PollSchedule.reschedule(limited, after: .rateLimited(retryAfter: nil), now: now)
        let failed = PollSchedule.reschedule(limited, after: .failed, now: now)
        #expect(failed.nextAttempt.timeIntervalSince(now) >= 60 && failed.nextAttempt.timeIntervalSince(now) <= 80)
        #expect(failed.backoff == limited.backoff)
    }

    @Test func anOldSnapshotStillLoads() throws {
        // Written before Codex, Antigravity and `history` existed.
        let json = """
        {"accounts":[{"id":"claude-a.json","label":"a@b","org":"Personal","fetchedAt":0}],
         "schedules":{"claude-a.json":{"nextAttempt":0,"backoff":300}},
         "goAccounts":[{"id":"go","label":"OpenCode Go"}],
         "goSchedules":{"go":{"nextAttempt":0,"backoff":0}}}
        """
        let stored = try JSONDecoder().decode(StoredSnapshot.self, from: Data(json.utf8))
        #expect(stored.accounts.count == 1 && stored.accounts[0].history.isEmpty)
        #expect(stored.schedules["claude-a.json"]?.backoff == 300)
        #expect(stored.goAccounts?.count == 1)
        #expect(stored.codexAccounts == nil && stored.antigravityAccounts == nil)
        #expect(stored.codexSchedules == nil && stored.antigravitySchedules == nil)
    }

    @Test func aSnapshotKeepsEveryProvidersKeys() throws {
        let stored = StoredSnapshot(
            accounts: [], schedules: [:], goAccounts: [], goSchedules: [:],
            codexAccounts: [CodexAccount(id: "c", label: "Codex")], codexSchedules: ["c": PollSchedule()],
            antigravityAccounts: [AntigravityAccount(id: "a", email: nil)], antigravitySchedules: ["a": PollSchedule()]
        )
        let data = try JSONEncoder().encode(stored)
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        #expect(Set(keys) == ["accounts", "schedules", "goAccounts", "goSchedules", "codexAccounts",
                              "codexSchedules", "antigravityAccounts", "antigravitySchedules"])
        let again = try JSONDecoder().decode(StoredSnapshot.self, from: data)
        #expect(again.codexAccounts?.first?.id == "c" && again.antigravityAccounts?.first?.id == "a")
    }
}

private extension GoAccount {
    /// A key whose 5 hour window is spent and resets `endingIn` from now.
    static func out(now: Date, endingIn: TimeInterval) -> GoAccount {
        var a = GoAccount(id: "go-out", label: "OpenCode Go")
        a.fetchedAt = now
        a.rolling = UsageWindow(utilization: 100, resetsAt: now + endingIn, exhaustedSince: now - 3600)
        a.weekly = UsageWindow(utilization: 10, resetsAt: now + 6 * 86_400)
        a.monthly = UsageWindow(utilization: 5, resetsAt: now + 20 * 86_400)
        return a
    }
}
