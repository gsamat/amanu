import Foundation

@MainActor
final class SweepScheduler {
    private enum State { case idle, waiting, sweeping(again: Bool) }

    private var state = State.idle
    private let waitForQueue: () async -> Void
    private let sweep: () async -> Void

    init(waitForQueue: @escaping () async -> Void, sweep: @escaping () async -> Void) {
        self.waitForQueue = waitForQueue
        self.sweep = sweep
    }

    var isBusy: Bool { if case .idle = state { false } else { true } }

    func request() {
        switch state {
        case .waiting, .sweeping(again: true): return
        case .sweeping(again: false): state = .sweeping(again: true)
        case .idle:
            state = .waiting
            Task { await self.run() }
        }
    }

    private func run() async {
        while true {
            await waitForQueue()
            state = .sweeping(again: false)
            await sweep()
            guard case .sweeping(again: true) = state else { break }
            state = .waiting
        }
        state = .idle
    }
}
