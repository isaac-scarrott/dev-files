import Foundation
import SQLite3
import UsageForecast

/// One OpenCode Go key's allowances. Go measures three nested windows in percent of their own
/// limit: a rolling 5 hours, the week, and the month. Any one of them running out stops every model.
struct GoAccount: Identifiable, Equatable, Codable {
    let id: String
    var label: String
    var rolling: UsageWindow?
    var weekly: UsageWindow?
    var monthly: UsageWindow?
    var fetchedAt: Date?
    var problem: String?
    /// Recent rolling readings, for the burn rate.
    var history: [Sample] = []

    init(id: String, label: String) {
        self.id = id
        self.label = label
    }

    // A snapshot written before a field existed must still load, or every key re-polls at once.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        rolling = try c.decodeIfPresent(UsageWindow.self, forKey: .rolling)
        weekly = try c.decodeIfPresent(UsageWindow.self, forKey: .weekly)
        monthly = try c.decodeIfPresent(UsageWindow.self, forKey: .monthly)
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        history = try c.decodeIfPresent([Sample].self, forKey: .history) ?? []
    }
}

// MARK: - Credentials

struct GoCredential: Sendable {
    let id: String
    let label: String
    let token: String
}

/// OpenCode keeps its keys in its own store. Read them from there rather than asking for a copy,
/// so rotating or adding a key in the console shows up here without doing anything else.
enum GoCredentials {
    private struct Stored: Decodable {
        let type: String?
        let key: String?
        let access: String?
        var token: String? { [key, access].compactMap { $0 }.first { !$0.isEmpty } }
    }

    private static var dataDirectory: URL {
        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg).appendingPathComponent("opencode")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/opencode")
    }

    static func load() -> [GoCredential] {
        let stored = fromDatabase()
        return stored.isEmpty ? fromAuthFile() : stored
    }

    /// The V2 credential table. Every key is pooled now, so inactive keys are listed too; created order
    /// keeps rows from swapping when the active key is switched.
    private static func fromDatabase() -> [GoCredential] {
        let url = dataDirectory.appendingPathComponent("opencode.db")
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return []
        }
        defer { sqlite3_close(handle) }
        // OpenCode writes this file while we read it; wait for its lock instead of giving up.
        sqlite3_busy_timeout(handle, 2000)

        let sql = """
            SELECT id, label, value FROM credential
            WHERE integration_id = 'opencode-go'
            ORDER BY time_created, id
            """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }

        var found: [GoCredential] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let id = text(statement, 0), let value = text(statement, 2),
                  let stored = try? JSONDecoder().decode(Stored.self, from: Data(value.utf8)),
                  let token = stored.token else { continue }
            found.append(GoCredential(id: id, label: text(statement, 1) ?? "OpenCode Go", token: token))
        }
        return found
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        sqlite3_column_text(statement, column).map { String(cString: $0) }
    }

    /// A V1 install keeps a single Console key in auth.json instead.
    private static func fromAuthFile() -> [GoCredential] {
        let url = dataDirectory.appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONDecoder().decode([String: Stored].self, from: data),
              let stored = root["opencode"], let token = stored.token else { return [] }
        return [GoCredential(id: "opencode", label: "OpenCode", token: token)]
    }
}

// MARK: - Client

private struct GoUsageResponse: Decodable {
    struct Window: Decodable {
        let status: String
        let percent: Double
        let resetsAt: Date?

        var window: UsageWindow { UsageWindow(utilization: percent, resetsAt: resetsAt) }
    }
    struct Usage: Decodable {
        let rolling: Window?
        let weekly: Window?
        let monthly: Window?
    }
    let usage: Usage
}

extension GoAccount {
    private static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

    /// On failure, keep the last good numbers and say why they're old, rather than blanking the row.
    static func fetch(_ cred: GoCredential, previous: GoAccount?) async -> (GoAccount, Outcome) {
        var account = previous ?? GoAccount(id: cred.id, label: cred.label)
        // A key can be renamed in OpenCode; the cached reading must not keep its old name.
        account.label = cred.label
        var request = URLRequest(url: usageURL)
        request.timeoutInterval = 10
        request.setValue("Bearer \(cred.token)", forHTTPHeaderField: "Authorization")

        var outcome = Outcome.failed
        let reply = await Reply.send(request)
        if case .body(let data) = reply {
            // Scheduled as a success even if the body is unreadable: a fast retry would only spend rate limit.
            outcome = .ok
            if let body = try? makeISODecoder().decode(GoUsageResponse.self, from: data) {
                let now = Date.now
                account.rolling = body.usage.rolling?.window.carryingExhaustion(from: account.rolling, at: now)
                account.weekly = body.usage.weekly?.window.carryingExhaustion(from: account.weekly, at: now)
                account.monthly = body.usage.monthly?.window.carryingExhaustion(from: account.monthly, at: now)
                account.fetchedAt = now
                account.problem = nil
                if let rolling = account.rolling { account.history = account.history.recording(rolling, at: now) }
            } else {
                account.problem = "Unexpected response"
            }
        } else if let failure = reply.failure(service: "OpenCode") {
            account.problem = failure.problem
            outcome = failure.outcome
        }
        return (account, outcome)
    }
}

// MARK: - Presentation

extension GoAccount {
    var outlook: Allowance {
        let at = fetchedAt ?? .now
        return Allowance(
            fiveHour: rolling?.projection(.fiveHour, at: at, history: history),
            week: weekly?.projection(.week, at: at),
            month: monthly?.projection(.month, at: at),
            showsMonth: true
        )
    }
}

extension [GoAccount] {
    /// Nil when there is no key: the provider is left out of the notch entirely. One key keeps its own
    /// headline; several keys are one pool, so the compact and subtitle only speak for the whole pool.
    func presentation(now: Date) -> ProviderPresentation? {
        guard !isEmpty else { return nil }
        let allowances = map(\.outlook)

        let rows = indices.map { i -> ExpandedRow in
            let account = self[i]
            let cells = allowances[i].cells(now: now)
            let stale = staleCaption(account.problem, fetchedAt: account.fetchedAt, now: now)
            let isDefault = account.label == "OpenCode Go"
            let label: String
            let caption: String?
            if count == 1 {
                // The console's default name for the key says nothing: the allowance covers every model.
                label = isDefault ? "All models" : account.label
                caption = stale ?? (isDefault ? "Go" : nil)
            } else {
                // Pooled keys are told apart on their rows, so the default name takes its position.
                label = isDefault ? "Account \(i + 1)" : account.label
                caption = stale
            }
            return ExpandedRow(id: account.id, label: label, caption: caption, captionWarns: stale != nil,
                               fiveHour: cells.fiveHour, week: cells.week, month: cells.month)
        }

        let members = indices.filter { self[$0].fetchedAt != nil }
        let memberAllowances = members.map { allowances[$0] }
        let bars: (fiveHour: CompactBar, longWindow: CompactBar)
        let walls: [ProviderWall]
        let subtitle: String?
        let subtitleWarns: Bool
        if count == 1 {
            bars = allowances.compactBars(now: now)
            walls = allowances.compactMap { $0.nextOut(now: now) }.map { ProviderWall(blackout: $0) }
            let soonest = walls.soonest(now: now)
            subtitle = soonest?.subtitle(now: now)
            subtitleWarns = soonest != nil
        } else if let blackout = poolBlackout(memberAllowances, now: now) {
            bars = memberAllowances.compactBars(now: now)
            let wall = ProviderWall(blackout: blackout)
            walls = [wall]
            subtitle = wall.subtitle(now: now, out: memberAllowances.count > 1 ? "All out" : "Out")
            subtitleWarns = true
        } else {
            bars = pooledBars(memberAllowances, now: now)
            walls = []
            let outNow = memberAllowances.filter {
                $0.nextOut(now: now).map { $0.start <= now.addingTimeInterval(60) } ?? false
            }.count
            // Some keys out and the rest holding: worth saying, not worth alarm.
            subtitle = outNow > 0 ? "\(outNow) of \(memberAllowances.count) limited" : nil
            subtitleWarns = false
        }

        return ProviderPresentation(
            compact: CompactProvider(id: "go", name: "OpenCode Go", mark: "opencode", fiveHour: bars.fiveHour,
                                     longWindow: bars.longWindow, dimmed: allSatisfy { $0.fetchedAt == nil }),
            walls: walls,
            group: ExpandedGroup(id: "go", mark: "opencode", name: "OpenCode Go",
                                 subtitle: subtitle, subtitleWarns: subtitleWarns, rows: rows)
        )
    }
}

/// The stretch when every fetched key is out together: the latest of their next stretches, ending as
/// soon as the first one comes back. A key with no stretch, or stretches that do not overlap, leaves
/// the pool open.
private func poolBlackout(_ members: [Allowance], now: Date) -> Blackout? {
    let stretches = members.compactMap { $0.nextOut(now: now) }
    guard !members.isEmpty, stretches.count == members.count else { return nil }
    let start = stretches.map(\.start).max()!
    let end = stretches.compactMap(\.end).min()
    guard end.map({ $0 > start }) ?? true else { return nil }
    return Blackout(start: start, end: end)
}

/// Without a blackout the compact stays calm and averages the keys: the plain mean of their 5h
/// windows, and of each key's fuller week-or-month window. A key with no reading for a window is left
/// out of that mean; no readings leaves the bar unread.
private func pooledBars(_ members: [Allowance], now: Date) -> (fiveHour: CompactBar, longWindow: CompactBar) {
    func mean(_ value: (Allowance) -> Double?) -> CompactBar {
        let readings = members.compactMap(value)
        guard !readings.isEmpty else { return .unread }
        return .window(readings.reduce(0, +) / Double(readings.count), warns: false)
    }
    return (
        mean { $0.fiveHour?.currentUtilization(at: now) },
        mean { member in
            [member.week, member.month].compactMap { $0?.currentUtilization(at: now) }.max()
        }
    )
}
