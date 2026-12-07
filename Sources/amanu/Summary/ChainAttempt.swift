import Foundation

struct ChainAttempt {
    static let maxDeferrals = 5

    private(set) var anyTransient = false
    private(set) var anyReached = false

    mutating func note(_ error: Error, from backend: LLMBackend) {
        if backend.failureIsTransient(error) { anyTransient = true }
        if !LLMError.isUnreachable(error) { anyReached = true }
    }

    enum Verdict: Equatable {
        case deferred(deferrals: Int?)
        case gaveUp(afterDeferrals: Int?)
    }

    func verdict(after deferrals: Int) -> Verdict {
        guard anyTransient else { return .gaveUp(afterDeferrals: nil) }
        guard anyReached else { return .deferred(deferrals: nil) }
        let counted = deferrals + 1
        return counted >= Self.maxDeferrals ? .gaveUp(afterDeferrals: counted) : .deferred(deferrals: counted)
    }

    static func fields(for verdict: Verdict, previous: Int, statusKey: String, fingerprintKey: String, countKey: String, fingerprint: @autoclosure () -> String?) -> [String: Any?] {
        switch verdict {
        case .deferred(let counted): return [statusKey: SessionState.deferred, fingerprintKey: nil, countKey: counted ?? (previous > 0 ? previous : nil)]
        case .gaveUp: return [statusKey: SessionState.failed, fingerprintKey: fingerprint(), countKey: nil]
        }
    }
}
