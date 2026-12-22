import Combine
import Foundation
import Network

struct FoundDevice: Identifiable {
    let name: String
    let endpoint: NWEndpoint

    var id: String { name }
}

/// 通过 Bonjour 搜索局域网内正在广播的「守望 Cam」摄像头端。
final class DeviceBrowser: ObservableObject {
    @Published var devices: [FoundDevice] = []
    @Published var isSearching: Bool = false
    @Published var browseError: String?

    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "watchcam.browser")

    func start() {
        stop()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjour(type: "_watchcam._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var list: [FoundDevice] = []
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint {
                    list.append(FoundDevice(name: name, endpoint: result.endpoint))
                }
            }
            list.sort { $0.name < $1.name }
            DispatchQueue.main.async {
                self?.devices = list
            }
        }
        b.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                switch state {
                case .ready:
                    self?.browseError = nil
                    self?.isSearching = true
                case .failed(let error):
                    self?.browseError = error.localizedDescription
                    self?.isSearching = false
                case .cancelled:
                    self?.isSearching = false
                default:
                    break
                }
            }
        }
        b.start(queue: queue)
        browser = b
        isSearching = true
    }

    func stop() {
        browser?.cancel()
        browser = nil
        isSearching = false
    }

    /// 把 Bonjour 服务解析成可访问的 http 地址，供 WKWebView 拉取 MJPEG 流。
    func resolve(_ endpoint: NWEndpoint, completion: @escaping (URL?) -> Void) {
        let conn = NWConnection(to: endpoint, using: .tcp)
        let workQueue = self.queue
        var finished = false

        func finish(_ url: URL?) {
            if finished { return }
            finished = true
            conn.cancel()
            DispatchQueue.main.async {
                completion(url)
            }
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                var url: URL?
                if let remote = conn.currentPath?.remoteEndpoint,
                   case let .hostPort(host, port) = remote {
                    var h = "\(host)"
                    if h.contains(":") && !h.hasPrefix("[") {
                        h = "[\(h)]"
                    }
                    url = URL(string: "http://\(h):\(port.rawValue)/stream")
                }
                finish(url)
            case .failed:
                finish(nil)
            default:
                break
            }
        }
        conn.start(queue: workQueue)
        workQueue.asyncAfter(deadline: .now() + 5) {
            finish(nil)
        }
    }
}
