import Foundation

enum ThisTurn {
    private nonisolated(unsafe) static var answers: [String: Any] = [:]
    private nonisolated(unsafe) static var forgetting = false

    static func answer<Value>(_ question: String, _ ask: () -> Value) -> Value {
        guard Thread.isMainThread else { return ask() }
        if let known = answers[question] as? Value { return known }
        let answer = ask()
        answers[question] = answer
        if !forgetting {
            forgetting = true
            DispatchQueue.main.async {
                answers = [:]
                forgetting = false
            }
        }
        return answer
    }

    static func forget() {
        if Thread.isMainThread { answers = [:] }
    }
}
