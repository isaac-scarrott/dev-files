import Foundation

/// What a usage endpoint answered, reduced to what every HTTP provider reacts to the same way.
enum Reply: Sendable {
    case body(Data)
    case signedOut
    case rateLimited(retryAfter: TimeInterval?)
    case status(Int)
    case offline

    static func send(_ request: URLRequest) async -> Reply {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .offline }
            switch http.statusCode {
            case 200:
                return .body(data)
            case 401, 403:
                return .signedOut
            case 429:
                return .rateLimited(
                    retryAfter: http.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init)
                )
            case let code:
                return .status(code)
            }
        } catch {
            return .offline
        }
    }

    /// The problem to show and how soon to try again, for every reply that carries no numbers.
    /// `service` names who answered in the "returned 500" case.
    func failure(service: String) -> (problem: String, outcome: Outcome)? {
        switch self {
        case .body: nil
        case .signedOut: ("Signed out", .rateLimited(retryAfter: nil))
        case .rateLimited(let retryAfter): ("Rate limited", .rateLimited(retryAfter: retryAfter))
        case .status(let code): ("\(service) returned \(code)", .failed)
        case .offline: ("Offline", .failed)
        }
    }
}
