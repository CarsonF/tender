import Foundation
import Network

/// Frigate servers announced over Bonjour as `_frigate._tcp`.
///
/// A `url` TXT entry gives the address to connect to, e.g. a proxy's public name:
/// `url=https://frigate.example.com`.
enum FrigateBonjour {
    struct Server: Sendable {
        let name: String
        let url: URL
    }

    /// Servers as they are found, until `timeout`. The same server can come more than once.
    static func browse(for timeout: Duration = .seconds(6)) -> AsyncStream<Server> {
        AsyncStream { continuation in
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_frigate._tcp", domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { results, _ in
                for result in results {
                    guard case let .service(name, _, _, _) = result.endpoint,
                          case let .bonjour(txt) = result.metadata,
                          let url = txt["url"].flatMap(URL.init(string:)),
                          url.scheme == "http" || url.scheme == "https" else { continue }
                    continuation.yield(Server(name: name, url: url))
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { continuation.finish() }
            }
            continuation.onTermination = { _ in browser.cancel() }
            browser.start(queue: .main)
            Task {
                try? await Task.sleep(for: timeout)
                continuation.finish()
            }
        }
    }
}
