import Foundation
import UsageForecast

/// One model group on an Antigravity account. Groups are separate allowances: Gemini can be spent
/// while Claude and GPT are untouched, so nothing here pools them.
struct AntigravityGroup: Identifiable, Equatable, Codable {
    /// The name Antigravity gives the group, which is stable across polls.
    let id: String
    /// What the expanded row calls it.
    let name: String
    /// What a wall in the notch calls it ("Gemini out 6h").
    let shortName: String
    var fiveHour: UsageWindow?
    var sevenDay: UsageWindow?
    /// Recent 5h readings, for the burn rate.
    var history: [Sample] = []

    init(id: String) {
        self.id = id
        (name, shortName) = Self.names(for: id)
    }

    // A snapshot written before a field existed must still load.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        shortName = try c.decode(String.self, forKey: .shortName)
        fiveHour = try c.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
        sevenDay = try c.decodeIfPresent(UsageWindow.self, forKey: .sevenDay)
        history = try c.decodeIfPresent([Sample].self, forKey: .history) ?? []
    }

    static func names(for raw: String) -> (name: String, shortName: String) {
        switch raw.lowercased() {
        case "claude and gpt models": ("Claude & GPT", "Claude & GPT")
        case "gemini models": ("Gemini Models", "Gemini")
        default: (raw, raw.split(separator: " ").first.map(String.init) ?? raw)
        }
    }
}

struct AntigravityAccount: Identifiable, Equatable, Codable {
    let id: String
    var email: String?
    var groups: [AntigravityGroup] = []
    var fetchedAt: Date?
    var problem: String?

    init(id: String, email: String?) {
        self.id = id
        self.email = email
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        groups = try c.decodeIfPresent([AntigravityGroup].self, forKey: .groups) ?? []
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt)
        problem = try c.decodeIfPresent(String.self, forKey: .problem)
    }

    /// "isaac.scarrott11" from "isaac.scarrott11@gmail.com": enough to tell accounts apart.
    var shortEmail: String? {
        email.flatMap { $0.split(separator: "@").first.map(String.init) }
    }
}

// MARK: - Credentials

struct AntigravityCredential: Sendable {
    let id: String
    let email: String?
    /// Nil when the sign-in is there but the CLI that reads its usage is not.
    let executable: URL?
}

/// Antigravity has no usage endpoint of its own to call: its CLI, `agy`, reads the quota, so the app
/// asks it. Either the CLI or its sign-in being present means there is an account to show.
enum AntigravityCredentials {
    private static var tokenURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    static func load() -> [AntigravityCredential] {
        let hasToken = FileManager.default.fileExists(atPath: tokenURL.path)
        let executable = locateAgy()
        guard hasToken || executable != nil else { return [] }
        let email = hasToken ? emailFromToken() : nil
        return [AntigravityCredential(id: email ?? "antigravity", email: email, executable: executable)]
    }

    private static func emailFromToken() -> String? {
        guard let data = try? Data(contentsOf: tokenURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let email = root["id_token_email"] as? String, !email.isEmpty else { return nil }
        return email
    }

    /// A launchd job has a bare PATH, so the usual install places are tried before it.
    static func locateAgy() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let fixed = [home.appendingPathComponent(".local/bin/agy").path, "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
        let onPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
            .map { "\($0)/agy" }
        return (fixed + onPath)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }
}

// MARK: - Running the CLI

/// A child process with a deadline. Both pipes are drained while it runs, so a chatty child cannot fill
/// one and stall.
final class AgyProcess: @unchecked Sendable {
    struct Result: Sendable {
        let status: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
    }

    private let process = Process()
    private let stdout = Pipe()
    private let stderr = Pipe()
    private let lock = NSLock()
    private var timedOut = false

    init(executable: URL, arguments: [String]) {
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice
    }

    /// Nil when the process could not be started.
    func run(timeout: TimeInterval) async -> Result? {
        do { try process.run() } catch { return nil }
        let deadline = Task {
            try await Task.sleep(for: .seconds(timeout))
            self.expire()
        }
        let out = stdout.fileHandleForReading
        let err = stderr.fileHandleForReading
        async let output = Task.detached { out.readDataToEndOfFile() }.value
        async let errors = Task.detached { err.readDataToEndOfFile() }.value
        let (outData, errData) = await (output, errors)
        await Task.detached { [process] in process.waitUntilExit() }.value
        deadline.cancel()
        let expired = lock.withLock { timedOut }
        return Result(status: process.terminationStatus, stdout: outData, stderr: errData, timedOut: expired)
    }

    private func expire() {
        lock.withLock {
            guard process.isRunning else { return }
            timedOut = true
            process.terminate()
        }
    }
}

// MARK: - Client

private struct AgyUsage: Decodable {
    struct Bucket: Decodable {
        let window: String?
        let remaining_fraction: Double?
        let reset_time: String?
    }
    struct Group: Decodable {
        let name: String
        let buckets: [Bucket]?
    }
    struct Output: Decodable {
        let groups: [Group]?
    }
    struct Command: Decodable {
        let data: Output?
    }
    let command: Command?

    var groups: [Group]? { command?.data?.groups }
}

extension AgyUsage.Bucket {
    /// `agy` reports what is left; everything else in the app measures what is used.
    var used: UsageWindow? {
        guard let remaining = remaining_fraction else { return nil }
        return UsageWindow(utilization: Swift.min(Swift.max((1 - remaining) * 100, 0), 100),
                           resetsAt: reset_time.flatMap(parseISODate))
    }
}

extension AntigravityAccount {
    private static let timeout: TimeInterval = 20

    /// On failure, keep the last good numbers and say why they're old, rather than blanking the rows.
    static func fetch(_ cred: AntigravityCredential, previous: AntigravityAccount?) async -> (AntigravityAccount, Outcome) {
        var account = previous ?? AntigravityAccount(id: cred.id, email: cred.email)
        account.email = cred.email ?? account.email
        guard let executable = cred.executable else {
            account.problem = "agy not installed"
            return (account, .failed)
        }
        guard let result = await AgyProcess(executable: executable, arguments: ["usage", "--json"])
            .run(timeout: timeout) else {
            account.problem = "Fetch failed"
            return (account, .failed)
        }
        if result.timedOut {
            account.problem = "Offline"
            return (account, .failed)
        }
        guard result.status == 0 else {
            if signedOut(result) {
                account.problem = "Signed out"
                return (account, .rateLimited(retryAfter: nil))
            }
            account.problem = "Fetch failed"
            return (account, .failed)
        }
        // Scheduled as a success even if the output is unreadable: a fast retry would only spend quota.
        let now = Date.now
        guard let groups = parseGroups(from: result.stdout, previous: account.groups, at: now) else {
            account.problem = "Unexpected response"
            return (account, .ok)
        }
        account.groups = groups
        account.fetchedAt = now
        account.problem = nil
        return (account, .ok)
    }

    /// The model groups in `agy usage --json` output, carrying history and exhaustion sightings over from
    /// `previous`; nil when the output holds no groups.
    static func parseGroups(from output: Data, previous: [AntigravityGroup], at now: Date) -> [AntigravityGroup]? {
        guard let groups = (try? JSONDecoder().decode(AgyUsage.self, from: output))?.groups, !groups.isEmpty
        else { return nil }
        return groups.map { group in
            let old = previous.first { $0.id == group.name }
            var next = AntigravityGroup(id: group.name)
            let five = group.buckets?.first { $0.window == "5h" }?.used
            let week = group.buckets?.first { $0.window == "weekly" }?.used
            next.fiveHour = five?.carryingExhaustion(from: old?.fiveHour, at: now)
            next.sevenDay = week?.carryingExhaustion(from: old?.sevenDay, at: now)
            next.history = old?.history ?? []
            if let five = next.fiveHour { next.history = next.history.recording(five, at: now) }
            return next
        }
    }

    /// The CLI says why it failed in words, not in a status code.
    private static func signedOut(_ result: AgyProcess.Result) -> Bool {
        let text = (String(decoding: result.stderr, as: UTF8.self) + String(decoding: result.stdout, as: UTF8.self))
            .lowercased()
        return ["sign in", "signed in", "log in", "logged in", "login", "unauthenticated", "unauthorized",
                "authenticat", "credentials", "token expired", "expired"].contains { text.contains($0) }
    }
}

// MARK: - Presentation

extension AntigravityGroup {
    /// Readings aren't stamped, so the account's fetch time is passed in.
    func outlook(at: Date) -> Allowance {
        Allowance(fiveHour: fiveHour?.projection(.fiveHour, at: at, history: history),
                  week: sevenDay?.projection(.week, at: at))
    }
}

extension AntigravityAccount {
    func outlooks() -> [Allowance] {
        let at = fetchedAt ?? .now
        return groups.map { $0.outlook(at: at) }
    }

    /// One wall per group that is out, each named for its group so a partial outage reads "Gemini out 6h".
    /// When every group is out for the same stretch the account as a whole is out, and nothing needs naming.
    func walls(now: Date) -> [ProviderWall] {
        let blackouts = outlooks().map { $0.nextOut(now: now) }
        let present = blackouts.compactMap { $0 }
        guard let first = present.first else { return [] }
        // The same event as the notch would say it: two groups that come back together are one outage.
        let firstEvent = ProviderWall(blackout: first).event(now: now)
        if present.count == blackouts.count,
           present.allSatisfy({ ProviderWall(blackout: $0).event(now: now) == firstEvent }) {
            return [ProviderWall(blackout: first)]
        }
        return zip(groups, blackouts).compactMap { group, blackout in
            blackout.map { ProviderWall(prefix: "\(group.shortName) ", blackout: $0) }
        }
    }
}

extension [AntigravityAccount] {
    /// Nil when there is no sign-in and no CLI: the provider is left out of the notch entirely.
    func presentation(now: Date) -> ProviderPresentation? {
        guard !isEmpty else { return nil }
        let allowances = flatMap { $0.outlooks() }
        let bars = allowances.compactBars(now: now)
        let walls = flatMap { $0.walls(now: now) }
        let soonest = walls.soonest(now: now)

        let rows = flatMap { account -> [ExpandedRow] in
            let stale = staleCaption(account.problem, fetchedAt: account.fetchedAt, now: now)
            // With several accounts the rows need telling apart; with one, the email sits under the name.
            let who = count > 1 ? account.shortEmail : nil
            guard !account.groups.isEmpty else {
                let cells = Allowance(fiveHour: nil, week: nil).cells(now: now)
                return [ExpandedRow(id: account.id, label: account.shortEmail ?? "Antigravity", caption: stale,
                                    captionWarns: stale != nil, fiveHour: cells.fiveHour, week: cells.week,
                                    month: cells.month)]
            }
            let outlooks = account.outlooks()
            return account.groups.indices.map { g in
                let cells = outlooks[g].cells(now: now)
                return ExpandedRow(id: "\(account.id)/\(account.groups[g].id)", label: account.groups[g].name,
                                   caption: stale ?? who, captionWarns: stale != nil,
                                   fiveHour: cells.fiveHour, week: cells.week, month: cells.month)
            }
        }

        let subtitle: String?
        if let soonest {
            subtitle = soonest.subtitle(now: now)
        } else {
            subtitle = count == 1 ? first?.shortEmail : nil
        }
        return ProviderPresentation(
            compact: CompactProvider(id: "antigravity", name: "Antigravity", mark: "antigravity",
                                     fiveHour: bars.fiveHour, longWindow: bars.longWindow,
                                     dimmed: allSatisfy { $0.fetchedAt == nil }),
            walls: walls,
            group: ExpandedGroup(id: "antigravity", mark: "antigravity", name: "Antigravity", subtitle: subtitle,
                                 subtitleWarns: soonest != nil, rows: rows)
        )
    }
}
