import Foundation
import UsageForecast

// Claude is a pool: every account cliproxy routes to shares the load, so the compact shows one pair for
// the pool, and an account's row shows the pool's schedule for it rather than its own pace.

struct AccountUsage: Identifiable, Equatable, Codable {
    let id: String
    let label: String
    let org: String
    var plan: String?
    /// Allowance multiple from the account's rate-limit tier: 20 for Max 20x, 5 for Max 5x.
    var capacity: Double?
    var profileFetchedAt: Date?
    var fiveHour: UsageWindow?
    var sevenDay: UsageWindow?
    var fetchedAt: Date?
    var problem: String?
    /// Whether the account bills past 100% instead of refusing, as last reported.
    var extraUsage: Bool?
    /// The guard has taken this account out of cliproxy's rotation to keep it off extra usage.
    var heldBack = false
    /// Recent 5h readings, for the burn rate.
    var history: [Sample] = []

    init(id: String, label: String, org: String) {
        self.id = id
        self.label = label
        self.org = org
    }

    // Snapshots written before `history` existed must still load: losing one re-polls every account at once.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        org = try c.decode(String.self, forKey: .org)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        capacity = try c.decodeIfPresent(Double.self, forKey: .capacity)
        profileFetchedAt = try c.decodeIfPresent(Date.self, forKey: .profileFetchedAt)
        fiveHour = try c.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
        sevenDay = try c.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        extraUsage = try c.decodeIfPresent(Bool.self, forKey: .extraUsage)
        heldBack = try c.decodeIfPresent(Bool.self, forKey: .heldBack) ?? false
        history = try c.decodeIfPresent([Sample].self, forKey: .history) ?? []
    }
}

// MARK: - Credentials

struct ClaudeCredential: Sendable {
    let id: String
    let label: String
    let org: String
    let token: String
}

/// cliproxy's auth files, one per Claude account. They are also where the extra-usage guard pauses an
/// account, by setting `disabled`.
enum ClaudeCredentials {
    static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cli-proxy-api")

    private struct File: Decodable {
        let email: String
        let access_token: String
        let organization_name: String?
        let disabled: Bool?
    }

    static func load(held: Set<String>) -> [ClaudeCredential] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("claude-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let file = try? JSONDecoder().decode(File.self, from: data),
                      file.disabled != true || held.contains(url.lastPathComponent) else { return nil }
                let parts = file.email.split(separator: "@", maxSplits: 1)
                let domain = parts.count > 1 ? parts[1].split(separator: ".").first.map(String.init) ?? "" : ""
                let org = file.organization_name ?? ""
                // cliproxy names personal orgs "<email>'s Organization"; that says nothing a reader needs.
                let orgLabel = org.isEmpty || org.hasSuffix("'s Organization") ? "Personal" : org
                return ClaudeCredential(id: url.lastPathComponent, label: "\(parts.first ?? "")@\(domain)",
                                        org: orgLabel, token: file.access_token)
            }
    }

    static func isDisabled(_ id: String) -> Bool {
        (try? Data(contentsOf: directory.appendingPathComponent(id))).map(ExtraUsageGuard.isDisabled(in:)) ?? false
    }

    /// Written in place, never by replacing the file: cliproxy ignores a replaced file whose content looks
    /// unchanged to it, so an atomic write would leave the account in rotation.
    static func setDisabled(_ disabled: Bool, id: String) -> Bool {
        let url = directory.appendingPathComponent(id)
        // Read right before writing: cliproxy rewrites the file whenever it refreshes the token.
        guard let old = try? Data(contentsOf: url), let new = ExtraUsageGuard.setDisabled(disabled, in: old) else { return false }
        if new == old { return true }
        guard let handle = try? FileHandle(forWritingTo: url) else { return false }
        defer { try? handle.close() }
        do {
            // Overwrite, then trim: the file is never empty while cliproxy might read it.
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: new)
            try handle.truncate(atOffset: UInt64(new.count))
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Client

private struct UsageResponse: Decodable {
    struct Window: Decodable {
        let utilization: Double
        let resets_at: Date?

        var window: UsageWindow { UsageWindow(utilization: utilization, resetsAt: resets_at) }
    }
    struct ExtraUsage: Decodable {
        let is_enabled: Bool?
    }
    let five_hour: Window?
    let seven_day: Window?
    let extra_usage: ExtraUsage?
}

private struct ProfileResponse: Decodable, Sendable {
    struct Organization: Decodable {
        let organization_type: String?
        let rate_limit_tier: String?
        /// Anthropic's own name for the plan, when it has one ("Ultra").
        let plan_display_name: String?
    }
    let organization: Organization?

    var capacity: Double? {
        let tier = organization?.rate_limit_tier ?? ""
        if tier.hasSuffix("_20x") { return 20 }
        if tier.hasSuffix("_5x") { return 5 }
        return organization?.organization_type == "claude_pro" ? 1 : nil
    }

    var plan: String? {
        guard let org = organization else { return nil }
        if let name = org.plan_display_name, !name.isEmpty { return name }
        switch org.organization_type {
        case "claude_team": return "Team"
        case "claude_enterprise": return "Enterprise"
        case "claude_pro": return "Pro"
        case "claude_max":
            let tier = org.rate_limit_tier ?? ""
            if tier.hasSuffix("_20x") { return "Max 20x" }
            if tier.hasSuffix("_5x") { return "Max 5x" }
            return "Max"
        default: return nil
        }
    }
}

enum ClaudeClient {
    private static let profileMaxAge: TimeInterval = 86400

    /// On failure, keep the last good numbers and say why they're old, rather than blanking the row.
    static func fetch(_ cred: ClaudeCredential, previous: AccountUsage?) async -> (AccountUsage, Outcome) {
        // The plan rarely changes, so it's carried forward and refetched once a day.
        let profileDue = previous?.capacity == nil
            || previous?.profileFetchedAt.map { Date.now.timeIntervalSince($0) > profileMaxAge } ?? true
        async let profile = profileDue ? fetchProfile(cred) : nil
        var usage = AccountUsage(id: cred.id, label: cred.label, org: cred.org)
        if let previous {
            usage.plan = previous.plan
            usage.capacity = previous.capacity
            usage.profileFetchedAt = previous.profileFetchedAt
            usage.fiveHour = previous.fiveHour
            usage.sevenDay = previous.sevenDay
            usage.fetchedAt = previous.fetchedAt
            usage.extraUsage = previous.extraUsage
            usage.heldBack = previous.heldBack
            usage.history = previous.history
        }
        var outcome = Outcome.failed
        let reply = await Reply.send(request("usage", cred))
        if case .body(let data) = reply {
            // Scheduled as a success even if the body is unreadable: a fast retry would only spend rate limit.
            outcome = .ok
            if let body = try? makeISODecoder().decode(UsageResponse.self, from: data) {
                let now = Date.now
                usage.fiveHour = body.five_hour?.window.carryingExhaustion(from: usage.fiveHour, at: now)
                usage.sevenDay = body.seven_day?.window.carryingExhaustion(from: usage.sevenDay, at: now)
                usage.fetchedAt = now
                usage.extraUsage = body.extra_usage?.is_enabled
                if let five = usage.fiveHour { usage.history = usage.history.recording(five, at: now) }
            } else {
                usage.problem = "Unexpected response"
            }
        } else if let failure = reply.failure(service: "Anthropic") {
            usage.problem = failure.problem
            outcome = failure.outcome
        }
        if let profile = await profile {
            usage.plan = profile.plan
            usage.capacity = profile.capacity ?? usage.capacity
            usage.profileFetchedAt = .now
        }
        return (usage, outcome)
    }

    private static func fetchProfile(_ cred: ClaudeCredential) async -> ProfileResponse? {
        guard case .body(let data) = await Reply.send(request("profile", cred)) else { return nil }
        return try? JSONDecoder().decode(ProfileResponse.self, from: data)
    }

    private static func request(_ endpoint: String, _ cred: ClaudeCredential) -> URLRequest {
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/\(endpoint)")!)
        req.timeoutInterval = 10
        req.setValue("Bearer \(cred.token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        return req
    }
}

// MARK: - Outlook

/// Where each of an account's windows is heading, from its latest reading and recent history.
struct Outlook {
    let fiveHour: Projection?
    let week: Projection?
}

/// Accounts whose plan hasn't loaded yet count as 5x: the smallest allowance cliproxy is likely to hold.
private let assumedCapacity = 5.0

extension AccountUsage {
    /// Anthropic has lifted the 5h limit on this account: it reports a week but no 5h window.
    var noFiveHourLimit: Bool { fetchedAt != nil && fiveHour == nil && sevenDay != nil }

    /// cliproxy is routing to it and it has reported: only these belong to the pool.
    var inPool: Bool { !heldBack && fetchedAt != nil }

    var outlook: Outlook {
        let at = fetchedAt ?? .now
        return Outlook(
            fiveHour: fiveHour?.projection(.fiveHour, at: at, history: history),
            week: sevenDay?.projection(.week, at: at)
        )
    }

    /// "Max 20x", "Team · Holibob": the plan leads; the org is only named when it isn't a personal one.
    var identity: String {
        let org = org == "Personal" ? nil : org
        let parts = [plan, org].compactMap { $0 }
        return parts.isEmpty ? self.org : parts.joined(separator: " · ")
    }
}

/// A held account says why it is out of rotation before it says anything else, and the staleness still
/// rides along: pausing it is not a reason to hide that its numbers are old.
func accountCaption(_ account: AccountUsage, identity: String, now: Date) -> String {
    let stale = staleCaption(account.problem, fetchedAt: account.fetchedAt, now: now)
    if account.heldBack {
        let paused = "Paused · keeping extra usage off"
        return stale.map { "\(paused) · \($0)" } ?? paused
    }
    return stale ?? identity
}

/// An exhausted week stops the 5h window too, and says so where the 5h reading would be.
func claudeBlockedBy(noLimit: Bool, week: Projection?) -> String? {
    guard !noLimit, week?.isExhausted == true else { return nil }
    return "wk lim"
}

struct PoolOutlook {
    let fiveHour: Blackout?
    let week: Blackout?
    /// Accounts at a limit right now, in either window.
    let limitedNow: Int
    /// False until some account has enough history to project: "clear" would be a guess.
    let canProject: Bool
    /// Accounts in the pool, which is also the denominator in "n of m limited".
    let members: Int

    /// The next time every account is out. The 5h simulation already takes weeks running out into
    /// account, so when it finds one it's never later than the week's.
    var nextOut: Blackout? { fiveHour ?? week }
}

struct PoolForecasts {
    let fiveHour: PoolForecast
    let week: PoolForecast
}

extension [AccountUsage] {
    /// Indices of the accounts in the pool; rows still list all of them.
    var poolIndices: [Int] { indices.filter { self[$0].inPool } }

    private func poolRows(_ outlooks: [Outlook]) -> [PoolMember] {
        poolIndices.map {
            PoolMember(fiveHour: outlooks[$0].fiveHour, week: outlooks[$0].week,
                       capacity: self[$0].capacity ?? assumedCapacity)
        }
    }

    /// True when every account in the pool has had its 5h limit lifted, so the pair has no 5h bar.
    var poolNoFiveHourLimit: Bool {
        let reporting = poolIndices.filter { self[$0].sevenDay != nil }
        return !reporting.isEmpty && reporting.allSatisfy { self[$0].fiveHour == nil }
    }

    /// One week simulation feeds the 5h one, so a caller that needs both the headline and the rows
    /// computes these once instead of once per surface.
    func poolForecasts(now: Date) -> PoolForecasts {
        let rows = poolRows(map(\.outlook))
        let both = Forecast.poolForecasts(rows, now: now)
        return PoolForecasts(fiveHour: both.fiveHour, week: both.week)
    }

    func poolOutlook(now: Date) -> PoolOutlook {
        poolOutlook(forecasts: poolForecasts(now: now))
    }

    func poolOutlook(forecasts: PoolForecasts) -> PoolOutlook {
        let own = map(\.outlook)
        let members = poolIndices
        return PoolOutlook(
            fiveHour: forecasts.fiveHour.blackout,
            week: forecasts.week.blackout,
            limitedNow: members.filter {
                own[$0].fiveHour?.isExhausted == true || own[$0].week?.isExhausted == true
            }.count,
            canProject: members.contains { own[$0].fiveHour?.rate != nil || own[$0].week?.rate != nil },
            members: members.count
        )
    }

    /// Each pool member's outlook with the shared pool's schedule standing in for its own: load moves
    /// to whoever is still open, so an open account runs out when the pool says, not at its own pace.
    /// A window already at its limit, or an account outside the pool, keeps its own outlook.
    func pooledOutlooks(now: Date) -> [Outlook] {
        pooledOutlooks(now: now, forecasts: poolForecasts(now: now))
    }

    func pooledOutlooks(now: Date, forecasts: PoolForecasts) -> [Outlook] {
        let own = map(\.outlook)
        let members = poolIndices
        let five = forecasts.fiveHour
        let week = forecasts.week
        func pooled(_ p: Projection?, _ slot: Int, _ forecast: PoolForecast) -> Projection? {
            guard let p, !p.isExhausted else { return p }
            let out = forecast.outageStart[slot].flatMap { out -> Date? in
                // A window that just refilled has no reset time yet, so the pool's new one stands in.
                guard let resetsAt = p.resetsAt else { return out }
                return out < resetsAt ? out : nil
            }
            // With nothing scheduled it stays a reading of zero, not a landing the row cannot name.
            if p.justReset, out == nil { return p }
            let landing = forecast.landing[slot] ?? p.projected ?? p.utilization
            let projected = out == nil ? Swift.min(landing, 99.99) : Swift.max(landing, 100)
            return Projection(at: p.at, utilization: p.utilization, resetsAt: p.resetsAt, rate: p.rate,
                              projected: projected, exhaustsAt: out)
        }
        /// Outside the pool an account keeps its own pace but has no schedule to show: no ghost bar and
        /// no "out in …" from a projection the pool never made.
        func unprojected(_ p: Projection) -> Projection {
            guard !p.isExhausted, !p.justReset else { return p }
            return Projection(at: p.at, utilization: p.utilization, resetsAt: p.resetsAt, rate: p.rate,
                              projected: nil, exhaustsAt: nil)
        }
        var result = own
        for (slot, index) in members.enumerated() {
            result[index] = Outlook(fiveHour: pooled(own[index].fiveHour, slot, five),
                                    week: pooled(own[index].week, slot, week))
        }
        for index in own.indices where !members.contains(index) {
            result[index] = Outlook(fiveHour: own[index].fiveHour.map(unprojected),
                                    week: own[index].week.map(unprojected))
        }
        return result
    }

    /// The pool's one pair for the compact: capacity-weighted usage, so a 20x account's points count four
    /// times a 5x account's. Amber comes from the pool's own forecast: a moderate average still warns when
    /// the pool as a whole runs out before the window resets. A member whose 5h limit was lifted still
    /// holds capacity, so it enters the 5h average as 0%.
    private func compactBars(pool: PoolOutlook) -> (fiveHour: CompactBar, week: CompactBar) {
        let members = poolIndices
        // Read the projections, not the raw windows: a window whose reset has passed has refilled and
        // must count as 0 rather than its stale reading.
        let outlooks = map(\.outlook)
        func average(_ window: (Outlook) -> Projection?, countMissingAsZero: Bool) -> Double? {
            var total = 0.0
            var used = 0.0
            for i in members {
                let weight = Swift.max(self[i].capacity ?? assumedCapacity, 0.1)
                if let projection = window(outlooks[i]) {
                    used += weight * projection.utilization
                    total += weight
                } else if countMissingAsZero {
                    total += weight
                }
            }
            guard total > 0 else { return nil }
            return used / total
        }
        let five: CompactBar = poolNoFiveHourLimit
            ? .limitless
            : average({ $0.fiveHour }, countMissingAsZero: true)
                .map { .window($0, warns: pool.fiveHour != nil) } ?? .unread
        let week: CompactBar = average({ $0.week }, countMissingAsZero: false)
            .map { .window($0, warns: pool.week != nil) } ?? .unread
        return (five, week)
    }

    /// Nil when there are no accounts: the provider is left out of the notch entirely.
    func presentation(now: Date) -> ProviderPresentation? {
        guard !isEmpty else { return nil }
        let forecasts = poolForecasts(now: now)
        let pool = poolOutlook(forecasts: forecasts)
        let outlooks = pooledOutlooks(now: now, forecasts: forecasts)
        let bars = compactBars(pool: pool)
        let walls = pool.nextOut.map { [ProviderWall(blackout: $0)] } ?? []

        let subtitle: String?
        let subtitleWarns: Bool
        if let wall = walls.first {
            subtitle = wall.subtitle(now: now, out: pool.members > 1 ? "All out" : "Out")
            subtitleWarns = true
        } else if pool.limitedNow > 0 {
            // Some are out and the rest hold: worth saying, not worth alarm.
            subtitle = "\(pool.limitedNow) of \(pool.members) limited"
            subtitleWarns = false
        } else {
            subtitle = nil
            subtitleWarns = false
        }

        let rows = indices.map { i -> ExpandedRow in
            let account = self[i]
            let caption = accountCaption(account, identity: account.identity, now: now)
            return ExpandedRow(
                id: account.id,
                label: account.label,
                caption: caption,
                captionWarns: caption != account.identity,
                fiveHour: MeterCellModel(
                    outlooks[i].fiveHour, now: now, noLimit: account.noFiveHourLimit, inPool: account.inPool,
                    blockedBy: claudeBlockedBy(noLimit: account.noFiveHourLimit, week: outlooks[i].week)
                ),
                week: MeterCellModel(outlooks[i].week, now: now, inPool: account.inPool),
                month: .blank
            )
        }
        return ProviderPresentation(
            compact: CompactProvider(id: "claude", name: "Claude", mark: "claude", fiveHour: bars.fiveHour,
                                     longWindow: bars.week, dimmed: poolIndices.isEmpty),
            walls: walls,
            group: ExpandedGroup(id: "claude", mark: "claude", name: "Claude", subtitle: subtitle,
                                 subtitleWarns: subtitleWarns, rows: rows)
        )
    }
}
