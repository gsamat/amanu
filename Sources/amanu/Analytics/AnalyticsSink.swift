import Foundation

final class AnalyticsSink: @unchecked Sendable {
    enum Delivery: Sendable { case all, accepted(Set<Int>), retry }
    typealias Transport = @Sendable (Data) async -> Delivery
    typealias Identity = @Sendable () -> (id: String, isFirstRun: Bool)
    enum Endpoint {
        static let url = URL(string: "https://stats.amanu.me/api/batch")!, websiteID = "8ece1241-c45f-4976-9b20-d7004b2359b8"
        static var isConfigured: Bool { !websiteID.hasPrefix("UMAMI_WEBSITE_ID_REPLACE") }
    }

    static let shared = AnalyticsSink(), capacity = 500, maximumAge: TimeInterval = 7 * 24 * 60 * 60
    static var defaultStore: URL { Home.current.analyticsPendingFile }
    private static let flushInterval: TimeInterval = 30, identifyKeys: Set<String> = ["website", "hostname", "language", "id", "timestamp"]

    private let queue = DispatchQueue(label: "me.samat.amanu.analytics"), store: URL, transport: Transport
    private let clock: @Sendable () -> Date, switchIsOn: @Sendable () -> Bool, identity: Identity
    private let appVersion: @Sendable () -> String?, markVersionSeen: @Sendable (String) -> Bool
    private let hasSomewhereToSend: Bool, schedulesSends: Bool
    private var pending: [[String: Any]] = [], flushWaiters: [@Sendable () -> Void] = []
    private var enabled = false, started = false, sending = false, identifier = "", surface = Analytics.Surface.app
    private var timer: DispatchSourceTimer?, observer: NSObjectProtocol?

    private static func defaultIdentity() -> (id: String, isFirstRun: Bool) {
        let first = AnalyticsIdentity.isFirstRun()
        return (AnalyticsIdentity.identifier(), first)
    }
    init(
        store: URL = AnalyticsSink.defaultStore, transport: Transport? = nil, clock: @escaping @Sendable () -> Date = { Date() },
        switchIsOn: @escaping @Sendable () -> Bool = { AnalyticsIdentity.isEnabled() }, identity: @escaping Identity = { AnalyticsSink.defaultIdentity() },
        appVersion: @escaping @Sendable () -> String? = { AnalyticsCatalogue.appVersion() },
        markVersionSeen: @escaping @Sendable (String) -> Bool = { AnalyticsIdentity.markVersionSeen($0) }, schedulesSends: Bool = true
    ) {
        self.store = store
        self.transport = transport ?? AnalyticsSink.post
        self.clock = clock
        self.switchIsOn = switchIsOn
        self.identity = identity
        self.appVersion = appVersion
        self.markVersionSeen = markVersionSeen
        self.hasSomewhereToSend = transport != nil || Endpoint.isConfigured
        self.schedulesSends = schedulesSends
    }
    deinit {
        timer?.cancel()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }
    var bufferedCount: Int { queue.sync { pending.count } }

    func start(surface: Analytics.Surface) {
        queue.async { [self] in
            guard !started else { return }
            started = true
            self.surface = surface
            observer = NotificationCenter.default.addObserver(forName: Config.didChange, object: nil, queue: nil) { [weak self] _ in
                guard let sink = self else { return }
                sink.queue.async { sink.reread() }
            }
            if schedulesSends {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + Self.flushInterval, repeating: Self.flushInterval)
                timer.setEventHandler { [weak self] in self?.send() }
                timer.resume()
                self.timer = timer
            }
            enabled = switchIsOn()
            if enabled { activate(loadDisk: true) } else { dropPending() }
        }
        if schedulesSends { queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.send() } }
    }

    private func activate(loadDisk: Bool) {
        let who = identity()
        identifier = who.id
        if loadDisk { loadPending() }
        if who.isFirstRun { append(.installed, [:]) }
        if let version = appVersion(), markVersionSeen(version) { append(.versionSeen, [:]) }
    }
    private func dropPending() {
        pending = []
        try? FileManager.default.removeItem(at: store)
    }
    private func reread() {
        guard started else { return }
        let nowEnabled = switchIsOn()
        guard nowEnabled != enabled else { return }
        enabled = nowEnabled
        if enabled { activate(loadDisk: false) } else { dropPending() }
    }

    func record(_ event: Analytics.Event, _ properties: [Analytics.Property: Analytics.Value]) {
        queue.async { [self] in
            guard started else { return }
            reread()
            if enabled { append(event, properties) }
        }
    }
    private func append(_ event: Analytics.Event, _ properties: [Analytics.Property: Analytics.Value]) {
        var data = AnalyticsCatalogue.sanitized(properties.reduce(into: AnalyticsCatalogue.personProperties()) { $0[$1.key.rawValue] = $1.value.json })
        data[Analytics.Property.surface.rawValue] = surface.rawValue
        pending.append(["queue_id": UUID().uuidString, "type": "event", "payload": [
            "hostname": "app.amanu.me", "url": "/", "title": "Amanu", "language": InterfaceLanguage.current.rawValue,
            "website": Endpoint.websiteID, "name": event.rawValue, "id": identifier, "timestamp": clock().timeIntervalSince1970, "data": data,
        ]])
        trim()
        savePending()
    }
    private func trim() { if pending.count > Self.capacity { pending.removeFirst(pending.count - Self.capacity) } }

    func flush(waitingUpTo seconds: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        flush { done.signal() }
        _ = done.wait(timeout: .now() + seconds)
    }
    func flush() async { await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in flush { done.resume() } } }
    func flush(then finished: @escaping @Sendable () -> Void) {
        queue.async { [self] in
            reread()
            guard enabled, !pending.isEmpty else { return finished() }
            flushWaiters.append(finished)
            send()
        }
    }

    private func send() {
        guard started else { return }
        reread()
        guard enabled, !pending.isEmpty, hasSomewhereToSend else { return finishFlushes() }
        guard !sending else { return }
        pending = pending.filter { !isExpired($0) }
        savePending()
        guard let batch = encode(pending) else { return finishFlushes() }
        sending = true
        Task { [self] in
            let delivery = await transport(batch.body)
            queue.async { [self] in
                sending = false
                reread()
                let accepted: Set<Int> = switch delivery {
                case .all: Set(batch.entries.indices)
                case .accepted(let indices): indices.intersection(batch.entries.indices)
                case .retry: []
                }
                if enabled, !accepted.isEmpty {
                    for entry in accepted.map({ batch.entries[$0] }) {
                        if let pos = pending.firstIndex(where: { $0["queue_id"] as? String == entry.queueID }) { pending[pos][entry.receiptKey] = true }
                    }
                    pending.removeAll { $0["identity_delivered"] as? Bool == true && $0["event_delivered"] as? Bool == true }
                    savePending()
                }
                if accepted.count == batch.entries.count, !pending.isEmpty, !flushWaiters.isEmpty { send() } else { finishFlushes() }
            }
        }
    }
    private func finishFlushes() {
        let waiters = flushWaiters
        flushWaiters.removeAll(keepingCapacity: true)
        waiters.forEach { $0() }
    }

    private func encode(_ events: [[String: Any]]) -> (body: Data, entries: [(queueID: String, receiptKey: String)])? {
        var wire: [[String: Any]] = [], entries: [(queueID: String, receiptKey: String)] = []
        eventLoop: for event in events {
            guard let queueID = event["queue_id"] as? String, var payload = event["payload"] as? [String: Any] else { continue }
            if let stamp = payload["timestamp"] as? Double {
                guard stamp.isFinite, stamp >= Double(Int64.min), stamp < Double(Int64.max) else { continue }
                payload["timestamp"] = Int64(stamp.rounded(.down))
            }
            if let data = payload["data"] as? [String: Any] { payload["data"] = AnalyticsCatalogue.sanitized(data) }
            for (type, key) in [("identify", "identity_delivered"), ("event", "event_delivered")] where event[key] as? Bool != true {
                if wire.count == 500 { break eventLoop }
                wire.append(["type": type, "payload": type == "identify" ? payload.filter { Self.identifyKeys.contains($0.key) } : payload])
                entries.append((queueID, key))
            }
        }
        guard !wire.isEmpty, let body = try? JSONSerialization.data(withJSONObject: wire) else { return nil }
        return (body, entries)
    }
    private static let post: Transport = { body in
        var req = URLRequest(url: Endpoint.url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.allHTTPHeaderFields = ["Content-Type": "application/json", "User-Agent": userAgent]
        req.httpBody = body
        guard let count = (try? JSONSerialization.jsonObject(with: body) as? [Any])?.count,
              let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse else { return .retry }
        return deliveryResponse(status: http.statusCode, data: data, sentCount: count)
    }
    static func deliveryResponse(status: Int, data: Data, sentCount: Int) -> Delivery {
        struct Receipt: Decodable {
            struct Failure: Decodable { let index: Int }
            let size: Int, processed: Int, errors: Int, details: [Failure], cache: String?
        }
        guard (200..<300).contains(status), (1...500).contains(sentCount),
              let r = try? JSONDecoder().decode(Receipt.self, from: data),
              r.size == sentCount, (0...sentCount).contains(r.errors), r.processed == sentCount - r.errors,
              r.processed == 0 || r.cache?.isEmpty == false, r.details.count == r.errors else { return .retry }
        let rejected = Set(r.details.map(\.index))
        guard rejected.count == r.errors, rejected.allSatisfy((0..<sentCount).contains) else { return .retry }
        return rejected.isEmpty ? .all : .accepted(Set(0..<sentCount).subtracting(rejected))
    }
    private func loadPending() {
        guard let data = try? Data(contentsOf: store),
              let stored = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["pending"] as? [[String: Any]] else { return }
        pending = stored.filter { !isExpired($0) }.map { $0["queue_id"] == nil ? $0.merging(["queue_id": UUID().uuidString]) { _, new in new } : $0 }
        trim()
    }
    private func savePending() {
        guard enabled, let data = try? JSONSerialization.data(withJSONObject: ["pending": pending]) else { return }
        try? FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: store, options: .atomic)
    }
    private func isExpired(_ event: [String: Any]) -> Bool {
        guard let stamp = (event["payload"] as? [String: Any])?["timestamp"] as? Double else { return false }
        return clock().timeIntervalSince(Date(timeIntervalSince1970: stamp)) > Self.maximumAge
    }
    private static var userAgent: String {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X \(os.majorVersion)_\(os.minorVersion)) Amanu/\(AnalyticsCatalogue.appVersion() ?? "development")"
    }
}
