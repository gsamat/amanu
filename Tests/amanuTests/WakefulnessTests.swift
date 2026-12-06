import Foundation
import Testing
@testable import amanu

/// Whether the Mac may sleep is a property of the whole machine, and the only
/// way to see it by hand is to leave a laptop open overnight and read the
/// battery in the morning — so the bits that decide it are checked here.
@Suite("The Mac idle-sleeps between meetings")
struct WakefulnessTests {
    @Test("Waiting for a meeting does not keep the Mac awake")
    func lifetimeAllowsIdleSleep() {
        #expect(!Wakefulness.lifetime.contains(.idleSystemSleepDisabled))
        #expect(Wakefulness.lifetime.contains(.userInitiatedAllowingIdleSystemSleep))
        #expect(Wakefulness.lifetime.contains(.suddenTerminationDisabled))
        #expect(Wakefulness.lifetime.contains(.automaticTerminationDisabled))
    }

    @Test("Recording and transcribing both keep the Mac awake")
    func meetingsHoldSleepOff() {
        #expect(Wakefulness.recording.contains(.idleSystemSleepDisabled))
        #expect(Wakefulness.transcribing.contains(.idleSystemSleepDisabled))
    }
}

private final class HoldCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var outstanding = 0
    private var taken = 0

    var held: Int { lock.lock(); defer { lock.unlock() }; return outstanding }
    var begun: Int { lock.lock(); defer { lock.unlock() }; return taken }

    func hold() -> Wakefulness.Hold {
        return { _ in
            self.lock.lock()
            self.outstanding += 1
            self.taken += 1
            self.lock.unlock()
            return {
                self.lock.lock()
                self.outstanding -= 1
                self.lock.unlock()
            }
        }
    }
}

@Suite(.freshHome(config: #"{"offline_echo_cancellation": false}"#))
struct DrainWakefulnessTests {
    @Test("The queue holds sleep off while it transcribes and gives it back when it is done")
    func holdLastsExactlyAsLongAsTheDrain() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        try recordings.session("2026-09-28 10-00")
        let holds = HoldCounter()
        let heldDuringWork = LockedList()
        let engine = FakeEngine("parakeet", answer: { audio, call in
            heldDuringWork.append(holds.held)
            return try FakeEngine.speech(audio, call)
        })
        let coordinator = TranscriptionCoordinator(
            engine: engine, onStop: { nil }, keepAwake: holds.hold())

        await coordinator.resumePending(root: recordings.root)
        await coordinator.waitUntilIdle()

        #expect(!heldDuringWork.values.isEmpty)
        #expect(heldDuringWork.values.allSatisfy { $0 == 1 }, "\(heldDuringWork.values)")
        #expect(holds.begun >= 1)
        #expect(holds.held == 0)
    }
}

private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []

    func append(_ value: Int) { lock.lock(); items.append(value); lock.unlock() }
    var values: [Int] { lock.lock(); defer { lock.unlock() }; return items }
}
