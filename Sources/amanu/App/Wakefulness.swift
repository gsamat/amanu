import Foundation

enum Wakefulness {
    static let lifetime: ProcessInfo.ActivityOptions = [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled, .automaticTerminationDisabled]
    static let recording: ProcessInfo.ActivityOptions = [.userInitiated, .idleSystemSleepDisabled]
    static let transcribing = recording

    typealias Hold = @Sendable (_ reason: String) -> () -> Void

    static let holdAwake: Hold = { reason in
        let activity = ProcessInfo.processInfo.beginActivity(options: Wakefulness.transcribing, reason: reason)
        return { ProcessInfo.processInfo.endActivity(activity) }
    }
}
