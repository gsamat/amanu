import Foundation

protocol MicTrackRecorder: AnyObject {
    func start(writingTo url: URL, callApps: [String]) throws
    func stop()
    func follow(callApps families: [String])
    func checkRoute()
    var firstBufferAt: Date? { get }
    var lastSoundAt: Date? { get }
    var levelMeasurable: Bool { get }
    func takeMeterPeak() -> Float?
    var isMuted: Bool { get set }
    var capture: MicRecorder.Capture { get }
    var restarts: [MicRecorder.Restart] { get }
    func installLiveAudioSink(_ sink: LiveAudioBufferRelay.Sink?)
    func setLiveAudioPaused(_ paused: Bool)
}

protocol SystemTrackRecorder: AnyObject {
    func start(writingTo url: URL, scope: SystemAudioRecorder.Scope) throws
    func stop()
    func refresh(scope newScope: SystemAudioRecorder.Scope)
    var scope: SystemAudioRecorder.Scope { get }
    var firstBufferAt: Date? { get }
    var lastSoundAt: Date? { get }
    var levelMeasurable: Bool { get }
    func takeMeterPeak() -> Float?
    var isMuted: Bool { get set }
    func installLiveAudioSink(_ sink: LiveAudioBufferRelay.Sink?)
    func setLiveAudioPaused(_ paused: Bool)
}

extension MicRecorder: MicTrackRecorder {}
extension SystemAudioRecorder: SystemTrackRecorder {}
