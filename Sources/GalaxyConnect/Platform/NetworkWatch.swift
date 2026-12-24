import Foundation
import Network

/// Calls `onChange` on the main thread each time the Mac gets a network, or moves to another one.
/// Cancel the monitor to stop.
@MainActor
func watchNetwork(_ onChange: @escaping @MainActor () -> Void) -> NWPathMonitor {
    let monitor = NWPathMonitor()
    var last: String??
    monitor.pathUpdateHandler = { path in
        let network = path.status == .satisfied ? "\(path.availableInterfaces.map(\.name)) \(path.gateways)" : nil
        MainActor.assumeIsolated {
            defer { last = .some(network) }
            // The first report is the network there was at the start.
            guard let last, network != nil, network != last else { return }
            onChange()
        }
    }
    monitor.start(queue: .main)
    return monitor
}
