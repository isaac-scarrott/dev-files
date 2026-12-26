import Foundation

/// `--worst-case` renders these instead of live data, to check layout against hostile input: names that
/// overflow, readings that are out of range, windows that are out, stale, signed out or never read.
extension UsageStore.Preview {
    static var worstCase: UsageStore.Preview {
        UsageStore.Preview(claude: .worstCase, codex: .worstCase, antigravity: .worstCase, go: .worstCase)
    }
}

private let hour: TimeInterval = 3600
private let day: TimeInterval = 86400

private func window(_ utilization: Double, in seconds: TimeInterval?) -> UsageWindow {
    UsageWindow(utilization: utilization, resetsAt: seconds.map { Date.now.addingTimeInterval($0) })
}

extension [AccountUsage] {
    static var worstCase: [AccountUsage] {
        func account(_ id: String, _ label: String, org: String, plan: String? = nil,
                     five: (Double, TimeInterval?)?, week: (Double, TimeInterval?)?,
                     fetchedAgo: TimeInterval? = 0, problem: String? = nil) -> AccountUsage {
            var a = AccountUsage(id: id, label: label, org: org)
            a.plan = plan
            a.fiveHour = five.map { window($0.0, in: $0.1) }
            a.sevenDay = week.map { window($0.0, in: $0.1) }
            a.fetchedAt = fetchedAgo.map { Date.now.addingTimeInterval(-$0) }
            a.problem = problem
            a.heldBack = id == "f"
            return a
        }
        return [
            account("a", "christopher.alexander.montgomery-wellington@holibob", org: "Holibob Engineering Platform Team (EU)",
                    plan: "Enterprise", five: (142, 40), week: (99.6, 6 * day + 23 * hour)),
            account("b", "a@b", org: "Personal", plan: "Max 20x", five: (-3, nil), week: (0, nil)),
            account("c", "李小龍@例え", org: "株式会社テスト", five: nil, week: nil, fetchedAgo: nil, problem: "Signed out"),
            account("d", "isaac@holibob", org: "Holibob", plan: "Team", five: (84.9, 4 * hour), week: (85, 2 * day),
                    fetchedAgo: hour, problem: "Offline"),
            // Burning hard an hour into the window: projects past 100% well before reset.
            account("e", "e@x", org: "Personal", plan: "Max 5x", five: (60, 4 * hour), week: (20, 6 * day)),
            account("f", "f@x", org: "Personal", five: (100, 25 * 60), week: (100, 3 * hour)),
        ]
    }
}

extension [CodexAccount] {
    static var worstCase: [CodexAccount] {
        func account(_ id: String, _ label: String, email: String?, plan: String?,
                     five: (Double, TimeInterval?)?, week: (Double, TimeInterval?)?,
                     fetchedAgo: TimeInterval? = 0, problem: String? = nil) -> CodexAccount {
            var a = CodexAccount(id: id, label: label)
            a.email = email
            a.plan = plan
            a.fiveHour = five.map { window($0.0, in: $0.1) }
            a.sevenDay = week.map { window($0.0, in: $0.1) }
            a.fetchedAt = fetchedAgo.map { Date.now.addingTimeInterval(-$0) }
            a.problem = problem
            return a
        }
        return [
            account("x1", "Codex", email: "a-very-long-chatgpt-login-name.with.dots@a-long-company-domain.example",
                    plan: "Enterprise", five: (100, 2 * hour), week: (61, 3 * day)),
            account("x2", "Codex", email: nil, plan: nil, five: nil, week: nil, fetchedAgo: nil, problem: "Signed out"),
        ]
    }
}

extension [AntigravityAccount] {
    static var worstCase: [AntigravityAccount] {
        var a = AntigravityAccount(id: "isaac.scarrott11@gmail.com", email: "isaac.scarrott11@gmail.com")
        var gemini = AntigravityGroup(id: "Gemini Models")
        gemini.fiveHour = window(100, in: 3 * hour)
        gemini.sevenDay = window(99.7, in: 5 * day + 3 * hour)
        var claudeGPT = AntigravityGroup(id: "Claude and GPT models")
        claudeGPT.fiveHour = window(100, in: nil)
        claudeGPT.sevenDay = window(12, in: 6 * day)
        a.groups = [gemini, claudeGPT]
        a.fetchedAt = .now

        var b = AntigravityAccount(id: "another-account-with-a-long-name@example.com",
                                   email: "another-account-with-a-long-name@example.com")
        b.problem = "Signed out"
        return [a, b]
    }
}

extension [GoAccount] {
    static var worstCase: [GoAccount] {
        func account(_ id: String, _ label: String,
                     rolling: (Double, TimeInterval?)?, weekly: (Double, TimeInterval?)?,
                     monthly: (Double, TimeInterval?)?,
                     fetchedAgo: TimeInterval? = 0, problem: String? = nil) -> GoAccount {
            var a = GoAccount(id: id, label: label)
            a.rolling = rolling.map { window($0.0, in: $0.1) }
            a.weekly = weekly.map { window($0.0, in: $0.1) }
            a.monthly = monthly.map { window($0.0, in: $0.1) }
            a.fetchedAt = fetchedAgo.map { Date.now.addingTimeInterval(-$0) }
            a.problem = problem
            return a
        }
        return [
            account("go1", "OpenCode Go", rolling: (142, 40), weekly: (61, 3 * day), monthly: (18, 27 * day)),
            account("go2", "team-key-with-a-long-name", rolling: (0, 4 * hour), weekly: (99.6, 6 * day),
                    monthly: (84.9, 2 * day), fetchedAgo: hour, problem: "Signed out"),
            account("go3", "OpenCode Go", rolling: nil, weekly: nil, monthly: nil, fetchedAgo: nil, problem: "Offline"),
        ]
    }
}
