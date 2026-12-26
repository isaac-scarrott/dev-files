import AppKit
import SwiftUI
import UsageForecast

/// Something with an id that polling can key its schedule on.
protocol Credentialed: Sendable {
    var id: String { get }
}

extension ClaudeCredential: Credentialed {}
extension CodexCredential: Credentialed {}
extension AntigravityCredential: Credentialed {}
extension GoCredential: Credentialed {}

/// Last known numbers and schedules, so a relaunch shows data at once and doesn't re-poll early. The
/// keys are the file format: a provider added later is optional, so an older snapshot still loads.
struct StoredSnapshot: Codable {
    var accounts: [AccountUsage]
    var schedules: [String: PollSchedule]
    var goAccounts: [GoAccount]?
    var goSchedules: [String: PollSchedule]?
    var codexAccounts: [CodexAccount]?
    var codexSchedules: [String: PollSchedule]?
    var antigravityAccounts: [AntigravityAccount]?
    var antigravitySchedules: [String: PollSchedule]?
}

/// Owns each provider's accounts and polls them. It holds no opinion about how they look: that is
/// `snapshot(now:)`, a pure function of what is held here.
@MainActor
final class UsageStore: ObservableObject {
    /// Fixed accounts for `--worst-case`: nothing is polled or saved.
    struct Preview {
        var claude: [AccountUsage] = []
        var codex: [CodexAccount] = []
        var antigravity: [AntigravityAccount] = []
        var go: [GoAccount] = []
    }

    @Published private(set) var claudeAccounts: [AccountUsage] = []
    @Published private(set) var codexAccounts: [CodexAccount] = []
    @Published private(set) var antigravityAccounts: [AntigravityAccount] = []
    @Published private(set) var goAccounts: [GoAccount] = []

    private static let snapshotURL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("NotchUsage/snapshot.json")
    private static let tick: Duration = .seconds(30)
    private static let heldKey = "extraUsageGuardHeld"

    /// Each source polls on its own schedule: a Go 429 must not delay the Claude accounts.
    private var claudeSchedules: [String: PollSchedule] = [:]
    private var codexSchedules: [String: PollSchedule] = [:]
    private var antigravitySchedules: [String: PollSchedule] = [:]
    private var goSchedules: [String: PollSchedule] = [:]
    private var refreshing = false
    /// Auth files the guard disabled itself. Kept across launches: a held account is skipped by everything else,
    /// so forgetting it would leave it disabled for good.
    private var held = Set(UserDefaults.standard.stringArray(forKey: UsageStore.heldKey) ?? [])

    init(preview: Preview? = nil) {
        if let preview {
            claudeAccounts = preview.claude
            codexAccounts = preview.codex
            antigravityAccounts = preview.antigravity
            goAccounts = preview.go
            return
        }
        if let data = try? Data(contentsOf: Self.snapshotURL),
           let snapshot = try? JSONDecoder().decode(StoredSnapshot.self, from: data) {
            claudeAccounts = snapshot.accounts
            claudeSchedules = snapshot.schedules
            goAccounts = snapshot.goAccounts ?? []
            goSchedules = snapshot.goSchedules ?? [:]
            codexAccounts = snapshot.codexAccounts ?? []
            codexSchedules = snapshot.codexSchedules ?? [:]
            antigravityAccounts = snapshot.antigravityAccounts ?? []
            antigravitySchedules = snapshot.antigravitySchedules ?? [:]
        }
        Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshDue()
                try? await Task.sleep(for: Self.tick)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.refreshDue() } }
        }
    }

    /// Everything the notch shows, for this moment.
    func snapshot(now: Date) -> NotchSnapshot {
        NotchSnapshot(claude: claudeAccounts, codex: codexAccounts, antigravity: antigravityAccounts,
                      go: goAccounts, now: now)
    }

    // MARK: Polling

    private func refreshDue() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        async let claude: Void = refreshClaude()
        async let codex: Void = refreshCodex()
        async let antigravity: Void = refreshAntigravity()
        async let go: Void = refreshGo()
        _ = await (claude, codex, antigravity, go)
    }

    private func refreshClaude() async {
        let now = Date.now
        let polled = await Self.poll(
            ClaudeCredentials.load(held: held), previous: claudeAccounts, schedules: claudeSchedules, now: now,
            fetch: { await ClaudeClient.fetch($0, previous: $1) },
            placeholder: { AccountUsage(id: $0.id, label: $0.label, org: $0.org) }
        )
        claudeSchedules = polled.schedules
        var merged = polled.accounts
        applyGuard(to: &merged, now: now)
        commit(merged, to: \.claudeAccounts)
    }

    private func refreshCodex() async {
        let polled = await Self.poll(
            CodexCredentials.load(), previous: codexAccounts, schedules: codexSchedules, now: .now,
            fetch: { await CodexAccount.fetch($0, previous: $1) },
            placeholder: { CodexAccount(id: $0.id, label: $0.label) }
        )
        codexSchedules = polled.schedules
        commit(polled.accounts, to: \.codexAccounts)
    }

    private func refreshAntigravity() async {
        let polled = await Self.poll(
            AntigravityCredentials.load(), previous: antigravityAccounts, schedules: antigravitySchedules,
            now: .now,
            fetch: { await AntigravityAccount.fetch($0, previous: $1) },
            placeholder: { AntigravityAccount(id: $0.id, email: $0.email) }
        )
        antigravitySchedules = polled.schedules
        commit(polled.accounts, to: \.antigravityAccounts)
    }

    private func refreshGo() async {
        let polled = await Self.poll(
            GoCredentials.load(), previous: goAccounts, schedules: goSchedules, now: .now,
            fetch: { await GoAccount.fetch($0, previous: $1) },
            placeholder: { GoAccount(id: $0.id, label: $0.label) }
        )
        goSchedules = polled.schedules
        commit(polled.accounts, to: \.goAccounts)
    }

    /// Publishes what changed, and saves: the schedules moved even when the numbers didn't.
    private func commit<A: Equatable>(_ accounts: [A], to keyPath: ReferenceWritableKeyPath<UsageStore, [A]>) {
        if accounts != self[keyPath: keyPath] {
            withAnimation(.spring(response: 0.5, dampingFraction: 1)) { self[keyPath: keyPath] = accounts }
        }
        saveSnapshot()
    }

    /// Fetches every credential that is due, concurrently, and returns one account per credential: the
    /// fresh reading, else the last known one, else an empty placeholder. Nothing here touches the store.
    nonisolated private static func poll<C: Credentialed, A: Identifiable & Sendable>(
        _ credentials: [C], previous: [A], schedules: [String: PollSchedule], now: Date,
        fetch: @escaping @Sendable (C, A?) async -> (A, Outcome),
        placeholder: @Sendable (C) -> A
    ) async -> (accounts: [A], schedules: [String: PollSchedule]) where A.ID == String {
        let known = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let due = credentials.filter { schedules[$0.id, default: PollSchedule()].nextAttempt <= now }

        var results: [String: A] = [:]
        var next = schedules
        await withTaskGroup(of: (A, Outcome).self) { group in
            for credential in due {
                let old = known[credential.id]
                group.addTask { await fetch(credential, old) }
            }
            for await (account, outcome) in group {
                results[account.id] = account
                next[account.id] = PollSchedule.reschedule(next[account.id, default: PollSchedule()],
                                                           after: outcome, now: now)
            }
        }
        return (credentials.map { results[$0.id] ?? known[$0.id] ?? placeholder($0) }, next)
    }

    private func saveSnapshot() {
        let snapshot = StoredSnapshot(
            accounts: claudeAccounts, schedules: claudeSchedules,
            goAccounts: goAccounts, goSchedules: goSchedules,
            codexAccounts: codexAccounts, codexSchedules: codexSchedules,
            antigravityAccounts: antigravityAccounts, antigravitySchedules: antigravitySchedules
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(at: Self.snapshotURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.snapshotURL, options: .atomic)
    }

    // MARK: Extra-usage guard

    /// Disables or re-enables accounts on extra usage so cliproxy stops routing to one that is about to bill
    /// overage. Runs on stored readings too, not only fresh ones: a held account's token may have expired, and its
    /// last reset time is then all that says when it is safe again.
    private func applyGuard(to accounts: inout [AccountUsage], now: Date) {
        let before = held
        for i in accounts.indices {
            let id = accounts[i].id
            if held.contains(id), !ClaudeCredentials.isDisabled(id) { held.remove(id) }
            let windows = [accounts[i].fiveHour, accounts[i].sevenDay].compactMap { $0 }
                .map { ExtraUsageGuard.Window(utilization: $0.utilization, resetsAt: $0.resetsAt) }
            switch ExtraUsageGuard.action(extraUsage: accounts[i].extraUsage, held: held.contains(id), windows: windows, now: now) {
            case .hold:
                if ClaudeCredentials.setDisabled(true, id: id) {
                    held.insert(id)
                    NSLog("extra-usage guard: paused %@", id)
                }
            case .release:
                if ClaudeCredentials.setDisabled(false, id: id) {
                    held.remove(id)
                    claudeSchedules[id, default: PollSchedule()].nextAttempt = now
                    NSLog("extra-usage guard: resumed %@", id)
                }
            case .none:
                break
            }
            accounts[i].heldBack = held.contains(id)
        }
        if held != before { UserDefaults.standard.set(Array(held), forKey: Self.heldKey) }
    }
}
