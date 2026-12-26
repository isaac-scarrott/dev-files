import Foundation
import UsageForecast

/// One ChatGPT login behind the Codex CLI. It has two windows, a rolling 5 hours and a week, and either
/// running out stops Codex.
struct CodexAccount: Identifiable, Equatable, Codable {
    let id: String
    let label: String
    var email: String?
    var plan: String?
    var fiveHour: UsageWindow?
    var sevenDay: UsageWindow?
    var fetchedAt: Date?
    var problem: String?
    /// Recent 5h readings, for the burn rate.
    var history: [Sample] = []

    init(id: String, label: String) {
        self.id = id
        self.label = label
    }

    // A snapshot written before a field existed must still load, or the account re-polls at once.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decode(String.self, forKey: .label)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        fiveHour = try c.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
        sevenDay = try c.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
        history = try c.decodeIfPresent([Sample].self, forKey: .history) ?? []
    }
}

// MARK: - Credentials

struct CodexCredential: Sendable {
    let id: String
    let label: String
    let accessToken: String
    let accountID: String
    /// From the login's own ID token, so the row has a name before the first fetch lands.
    let email: String?
    let plan: String?
}

/// The Codex CLI keeps its ChatGPT login in `~/.codex/auth.json`. It refreshes the token itself whenever
/// it runs, so reading the file each poll is enough.
enum CodexCredentials {
    private struct AuthFile: Decodable {
        struct Tokens: Decodable {
            let access_token: String?
            let account_id: String?
            let id_token: String?
        }
        let tokens: Tokens?
    }

    /// The ID token's payload: who the login is and which plan it is on.
    private struct Claims: Decodable {
        struct Auth: Decodable {
            let chatgpt_plan_type: String?
        }
        let email: String?
        let auth: Auth?

        enum CodingKeys: String, CodingKey {
            case email
            case auth = "https://api.openai.com/auth"
        }
    }

    static var authURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
    }

    static func load() -> [CodexCredential] {
        guard let data = try? Data(contentsOf: authURL),
              let file = try? JSONDecoder().decode(AuthFile.self, from: data),
              let tokens = file.tokens, let access = tokens.access_token, !access.isEmpty else { return [] }
        let claims = tokens.id_token.flatMap(claims(in:))
        let accountID = tokens.account_id ?? ""
        return [CodexCredential(
            id: accountID.isEmpty ? "codex" : accountID,
            label: "Codex",
            accessToken: access,
            accountID: accountID,
            email: claims?.email,
            plan: claims?.auth?.chatgpt_plan_type.map(CodexPlan.display)
        )]
    }

    private static func claims(in jwt: String) -> Claims? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONDecoder().decode(Claims.self, from: data)
    }
}

enum CodexPlan {
    /// "plus" → "Plus". Anything unfamiliar is still capitalised rather than dropped.
    static func display(_ raw: String) -> String {
        switch raw.lowercased() {
        case "plus": "Plus"
        case "pro": "Pro"
        case "team": "Team"
        case "enterprise": "Enterprise"
        case "free": "Free"
        default: raw.prefix(1).uppercased() + raw.dropFirst()
        }
    }
}

// MARK: - Client

private struct CodexUsageResponse: Decodable {
    struct Window: Decodable {
        let used_percent: Double
        /// Unix seconds.
        let reset_at: Double?

        var window: UsageWindow {
            UsageWindow(utilization: used_percent, resetsAt: reset_at.map(Date.init(timeIntervalSince1970:)))
        }
    }
    struct RateLimit: Decodable {
        let primary_window: Window?
        let secondary_window: Window?
    }
    let email: String?
    let plan_type: String?
    let rate_limit: RateLimit?
}

extension CodexAccount {
    private static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    /// On failure, keep the last good numbers and say why they're old, rather than blanking the row.
    static func fetch(_ cred: CodexCredential, previous: CodexAccount?) async -> (CodexAccount, Outcome) {
        var account = previous ?? CodexAccount(id: cred.id, label: cred.label)
        account.email = account.email ?? cred.email
        account.plan = account.plan ?? cred.plan
        var request = URLRequest(url: usageURL)
        request.timeoutInterval = 10
        request.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        if !cred.accountID.isEmpty { request.setValue(cred.accountID, forHTTPHeaderField: "ChatGPT-Account-Id") }
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        var outcome = Outcome.failed
        let reply = await Reply.send(request)
        if case .body(let data) = reply {
            // Scheduled as a success even if the body is unreadable: a fast retry would only spend rate limit.
            outcome = .ok
            if let read = account.applying(data, at: .now) {
                account = read
            } else {
                account.problem = "Unexpected response"
            }
        } else if let failure = reply.failure(service: "ChatGPT") {
            account.problem = failure.problem
            outcome = failure.outcome
        }
        return (account, outcome)
    }

    /// This account with a usage response read into it, or nil when the response isn't one.
    func applying(_ data: Data, at now: Date) -> CodexAccount? {
        guard let body = try? JSONDecoder().decode(CodexUsageResponse.self, from: data) else { return nil }
        var next = self
        next.fiveHour = body.rate_limit?.primary_window?.window.carryingExhaustion(from: fiveHour, at: now)
        next.sevenDay = body.rate_limit?.secondary_window?.window.carryingExhaustion(from: sevenDay, at: now)
        next.email = body.email ?? email
        next.plan = body.plan_type.map(CodexPlan.display) ?? plan
        next.fetchedAt = now
        next.problem = nil
        if let five = next.fiveHour { next.history = history.recording(five, at: now) }
        return next
    }
}

// MARK: - Presentation

extension CodexAccount {
    var outlook: Allowance {
        let at = fetchedAt ?? .now
        return Allowance(fiveHour: fiveHour?.projection(.fiveHour, at: at, history: history),
                         week: sevenDay?.projection(.week, at: at))
    }
}

extension [CodexAccount] {
    /// Nil when there is no login: the provider is left out of the notch entirely.
    func presentation(now: Date) -> ProviderPresentation? {
        guard !isEmpty else { return nil }
        let allowances = map(\.outlook)
        let bars = allowances.compactBars(now: now)
        let walls = allowances.compactMap { $0.nextOut(now: now) }.map { ProviderWall(blackout: $0) }
        let soonest = walls.soonest(now: now)

        let rows = indices.map { i -> ExpandedRow in
            let account = self[i]
            let cells = allowances[i].cells(now: now)
            let stale = staleCaption(account.problem, fetchedAt: account.fetchedAt, now: now)
            return ExpandedRow(id: account.id, label: account.email ?? account.label,
                               caption: stale ?? account.plan, captionWarns: stale != nil,
                               fiveHour: cells.fiveHour, week: cells.week, month: cells.month)
        }
        return ProviderPresentation(
            compact: CompactProvider(id: "codex", name: "Codex", mark: "openai", fiveHour: bars.fiveHour,
                                     longWindow: bars.longWindow, dimmed: allSatisfy { $0.fetchedAt == nil }),
            walls: walls,
            group: ExpandedGroup(id: "codex", mark: "openai", name: "Codex",
                                 subtitle: soonest?.subtitle(now: now), subtitleWarns: soonest != nil, rows: rows)
        )
    }
}
