import Foundation
import Network

final class NetworkMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "me.samat.amanu.network")
    private var wasSatisfied: Bool?
    private let onReturn: @Sendable () -> Void

    init(onReturn: @escaping @Sendable () -> Void) { self.onReturn = onReturn }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let satisfied = path.status == .satisfied
            defer { self.wasSatisfied = satisfied }
            if self.wasSatisfied == false, satisfied { self.onReturn() }
        }
        monitor.start(queue: queue)
    }

    func stop() { monitor.cancel() }
}
