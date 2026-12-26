import Foundation
import UsageForecast

// Everything the notch shows is decided here, once per tick, as plain values: `NotchSnapshot` is
// computed from the four providers' accounts and the clock, and the views only draw it. Compact bars,
// the right-wing event, each group's subtitle and every meter cell are read from the same projections
// and the same `wall` rule, so they cannot disagree.

extension Double {
    /// Rounded once, so the number shown and the bar drawn for it can never disagree.
    var displayPercent: Double { Swift.min(Swift.max(self, 0), 100).rounded() }
}

/// A countdown for the tight places: "2d 4h", "4h 35m", "6h", "now". Never negative, never a clock
/// reading, and no "in": the caller adds that where there is room. Rounded to five minutes, which is as
/// precise as a forecast gets.
func whenShort(_ date: Date, now: Date) -> String {
    let rounded = (date.timeIntervalSince(now) / (5 * 60)).rounded() * (5 * 60)
    guard rounded >= 60 else { return "now" }
    let s = Int(rounded)
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return h > 0 ? "\(d)d \(h)h" : "\(d)d" }
    if h > 0 { return m > 0 ? "\(h)h \(m)m" : "\(h)h" }
    return "\(m)m"
}

/// "in 2h" for a sentence; "now" stands alone.
private func inPhrase(_ short: String) -> String { short == "now" ? "now" : "in \(short)" }

/// A failed poll with recent numbers on screen isn't worth flagging; it only matters once they go stale.
func staleCaption(_ problem: String?, fetchedAt: Date?, now: Date) -> String? {
    guard let problem else { return nil }
    guard let fetchedAt else { return problem }
    guard now.timeIntervalSince(fetchedAt) > 15 * 60 else { return nil }
    return "\(problem) · \(agoText(fetchedAt, now: now))"
}

/// "1h ago" rather than "1 hour ago": the caption shares a narrow column with the numbers.
func agoText(_ date: Date, now: Date) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 60 { return "just now" }
    let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
    if d > 0 { return "\(d)d ago" }
    if h > 0 { return "\(h)h ago" }
    return "\(m)m ago"
}

// MARK: - Compact

/// One of the two stacked bars in a provider's compact cluster.
struct CompactBar: Equatable {
    let utilization: Double
    let warns: Bool
    /// The window has no limit at all: an empty, fainter track.
    let noLimit: Bool
    /// Nothing has been read for this window: a track and no fill.
    let missing: Bool

    static func window(_ utilization: Double, warns: Bool) -> CompactBar {
        CompactBar(utilization: Swift.min(Swift.max(utilization, 0), 100), warns: warns, noLimit: false, missing: false)
    }
    static let limitless = CompactBar(utilization: 0, warns: false, noLimit: true, missing: false)
    static let unread = CompactBar(utilization: 0, warns: false, noLimit: false, missing: true)
}

struct CompactProvider: Equatable, Identifiable {
    let id: String
    let name: String
    /// Name of the bundled vector.
    let mark: String
    let fiveHour: CompactBar
    /// The window that stops this provider on a longer horizon: the week, or the tighter of week and month.
    let longWindow: CompactBar
    let dimmed: Bool
}

struct CompactEvent: Equatable {
    let mark: String
    let providerLabel: String
    let text: String
    /// Other walls waiting behind this one.
    let extraCount: Int
}

// MARK: - Walls

/// A stretch when a provider (or one part of it, like a model group) is out, named for the notch.
struct ProviderWall: Equatable {
    /// Names the part that is out ("Gemini "), with its trailing space; empty when the wall is the whole provider.
    var prefix = ""
    let blackout: Blackout

    func event(now: Date) -> WallEvent {
        let b = blackout
        if b.start <= now.addingTimeInterval(60) {
            let back = b.end.flatMap { $0 > now ? "back \(whenShort($0, now: now))" : nil } ?? "out"
            return WallEvent(text: prefix + back, sortDate: b.end ?? .distantFuture, isUpcoming: false)
        }
        return WallEvent(text: prefix + "out \(whenShort(b.start, now: now))", sortDate: b.start, isUpcoming: true)
    }

    /// The group's second line. A named wall reads exactly as the right wing does; a whole-provider
    /// wall has room for a sentence. `out` is how the provider says "out" ("All out" for a pool).
    func subtitle(now: Date, out: String = "Out") -> String {
        let event = event(now: now)
        guard prefix.isEmpty else { return event.text }
        if event.isUpcoming { return "\(out) \(inPhrase(whenShort(blackout.start, now: now)))" }
        if let end = blackout.end, end > now { return "Back \(inPhrase(whenShort(end, now: now)))" }
        return out
    }
}

struct WallEvent: Equatable {
    let text: String
    /// When this wall next changes state: its start while upcoming, its end while ongoing.
    let sortDate: Date
    let isUpcoming: Bool

    /// The earliest change of state wins; on a tie an incoming wall outranks a recovery.
    func precedes(_ other: WallEvent) -> Bool {
        sortDate != other.sortDate ? sortDate < other.sortDate : (isUpcoming && !other.isUpcoming)
    }
}

extension [ProviderWall] {
    func soonest(now: Date) -> ProviderWall? {
        self.min { $0.event(now: now).precedes($1.event(now: now)) }
    }
}

// MARK: - Expanded

struct MeterCellModel: Equatable {
    enum Kind: Equatable { case window, noLimit, missing, blank }

    let percentText: String
    let solid: Double
    /// Where the window lands at reset at the current pace; equal to `solid` where nothing is scheduled.
    let projected: Double
    let warns: Bool
    let dimmed: Bool
    let timeText: String
    let kind: Kind

    static let blank = MeterCellModel(percentText: "", solid: 0, projected: 0, warns: false, dimmed: false,
                                      timeText: "", kind: .blank)

    /// One window's whole state, decided once. `blockedBy` names the other window that is holding this
    /// one shut ("wk lim"); `inPool` is false for an account cliproxy isn't routing to, which has no
    /// schedule to project.
    init(_ projection: Projection?, now: Date, noLimit: Bool = false, inPool: Bool = true,
         blockedBy: String? = nil) {
        if noLimit {
            self.init(percentText: "No limit", solid: 0, projected: 0, warns: false, dimmed: false,
                      timeText: "", kind: .noLimit)
            return
        }
        guard let p = projection else {
            self.init(percentText: "–", solid: 0, projected: 0, warns: false, dimmed: true,
                      timeText: "", kind: .missing)
            return
        }
        // A reset that has passed refilled the window, whatever the last reading said.
        if p.justReset || (p.resetsAt.map { $0 <= now } ?? false) {
            self.init(percentText: "0%", solid: 0, projected: 0, warns: false, dimmed: false,
                      timeText: "just reset", kind: .window)
            return
        }
        let pct = p.utilization.displayPercent
        if let blockedBy {
            self.init(percentText: "\(Int(pct))%", solid: pct, projected: pct, warns: false, dimmed: true,
                      timeText: blockedBy, kind: .window)
            return
        }
        let time: String
        if p.isExhausted {
            time = p.resetsAt.map { whenShort($0, now: now) } ?? ""
        } else if let out = p.exhaustsAt {
            // A carried-out window crossed the limit after its reading: say it is out now, never
            // feed a past moment to the countdown.
            time = out > now ? "out \(whenShort(out, now: now))" : "out now"
        } else {
            time = p.resetsAt.map { whenShort($0, now: now) } ?? ""
        }
        // Out of the pool nothing is scheduled for this account, so only its own limit can make it amber.
        let landing = inPool ? Swift.min(Swift.max(p.projected ?? pct, pct), 100) : pct
        self.init(percentText: "\(Int(pct))%", solid: pct, projected: landing,
                  warns: inPool ? p.warns : p.isExhausted, dimmed: false, timeText: time, kind: .window)
    }

    private init(percentText: String, solid: Double, projected: Double, warns: Bool, dimmed: Bool,
                 timeText: String, kind: Kind) {
        self.percentText = percentText
        self.solid = solid
        self.projected = projected
        self.warns = warns
        self.dimmed = dimmed
        self.timeText = timeText
        self.kind = kind
    }
}

struct ExpandedRow: Equatable, Identifiable {
    let id: String
    let label: String
    let caption: String?
    /// The caption is a problem or a pause, not a plain description.
    let captionWarns: Bool
    let fiveHour: MeterCellModel
    let week: MeterCellModel
    let month: MeterCellModel
}

struct ExpandedGroup: Equatable, Identifiable {
    let id: String
    let mark: String
    let name: String
    /// Second line of the provider column: a wall in amber, or something calm and muted, or nothing.
    let subtitle: String?
    let subtitleWarns: Bool
    let rows: [ExpandedRow]
}

// MARK: - Snapshot

/// One provider's contribution to the snapshot, built by that provider from its own accounts.
struct ProviderPresentation {
    let compact: CompactProvider
    let walls: [ProviderWall]
    let group: ExpandedGroup
}

/// Every surface of the notch, computed once per tick in a fixed provider order. A provider with no
/// accounts is left out entirely.
struct NotchSnapshot: Equatable {
    let providers: [CompactProvider]
    let compactEvent: CompactEvent?
    let groups: [ExpandedGroup]

    var isEmpty: Bool { groups.isEmpty }

    init(claude: [AccountUsage], codex: [CodexAccount], antigravity: [AntigravityAccount],
         go: [GoAccount], now: Date) {
        self.init(
            [claude.presentation(now: now), codex.presentation(now: now),
             antigravity.presentation(now: now), go.presentation(now: now)].compactMap { $0 },
            now: now
        )
    }

    init(_ presentations: [ProviderPresentation], now: Date) {
        providers = presentations.map(\.compact)
        groups = presentations.map(\.group)
        let events = presentations.flatMap { p in
            p.walls.map { (provider: p.compact, event: $0.event(now: now)) }
        }
        let first = events.min { $0.event.precedes($1.event) }
        compactEvent = first.map {
            CompactEvent(mark: $0.provider.mark, providerLabel: $0.provider.name, text: $0.event.text,
                         extraCount: Swift.max(events.count - 1, 0))
        }
    }
}
