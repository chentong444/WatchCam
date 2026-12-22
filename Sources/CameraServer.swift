import AVFoundation
import Combine
import Network
import UIKit

struct MotionEvent: Identifiable {
    let id = UUID()
    let date: Date
    let image: UIImage?
}

enum CameraState: Equatable {
    case idle
    case starting
    case running
    case denied
    case failed(String)
}

/// 把本机摄像头变成局域网内的 MJPEG 流，并通过 Bonjour 广播为 `_watchcam._tcp`。
final class CameraServer: NSObject, ObservableObject {
    @Published var state: CameraState = .idle
    @Published var clients: Int = 0
    @Published var fps: Int = 0
    @Published var events: [MotionEvent] = []
    @Published var motionEnabled: Bool = true
    @Published var quality: Int = 1
    @Published var startedAt: Date?
    @Published var lastError: String?
    /// 局域网网页访问端口（首选 8080，被占用时退回系统分配）
    @Published var port: UInt16 = 0
    /// 本机 Wi-Fi 地址，用于拼出 `http://<ip>:<port>/`
    @Published var localIP: String?

    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "watchcam.session")
    private let frameQueue = DispatchQueue(label: "watchcam.frames")
    private let netQueue = DispatchQueue(label: "watchcam.net")

    private var listener: NWListener?
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var clientsMap: [ObjectIdentifier: NWConnection] = [:]

    private let ciContext = CIContext()
    private var latestJPEG: Data?
    private var lastBroadcast = Date.distantPast
    private var lastMotionCheck = Date.distantPast
    private var prevLuma: [UInt8]?
    private var lastEventAt = Date.distantPast

    private var fpsWindowStart = Date()
    private var fpsFrames = 0
    private var outputConfigured = false

    // MARK: - 对外控制

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            begin()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    if granted {
                        self.begin()
                    } else {
                        self.state = .denied
                    }
                }
            }
        default:
            state = .denied
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            self?.session.stopRunning()
        }
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.listener?.cancel()
            self.listener = nil
            for (_, conn) in self.clientsMap { conn.cancel() }
            for (_, conn) in self.pending { conn.cancel() }
            self.clientsMap.removeAll()
            self.pending.removeAll()
            self.latestJPEG = nil
            DispatchQueue.main.async {
                self.clients = 0
                self.fps = 0
                self.startedAt = nil
                self.port = 0
                self.localIP = nil
                self.state = .idle
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    func setQuality(_ value: Int) {
        guard value != quality else { return }
        quality = value
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            let target = self.preset(for: value)
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(target) {
                self.session.sessionPreset = target
            }
            self.session.commitConfiguration()
            self.applyOrientation()
        }
    }

    // MARK: - 启动流程

    private func begin() {
        state = .starting
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                try self.configureSession()
            } catch {
                DispatchQueue.main.async {
                    self.state = .failed(error.localizedDescription)
                }
                return
            }
            self.session.startRunning()
            self.applyOrientation()
            DispatchQueue.main.async {
                self.state = .running
                self.startedAt = Date()
                UIApplication.shared.isIdleTimerDisabled = true
            }
            self.startListener()
        }
    }

    private func preset(for q: Int) -> AVCaptureSession.Preset {
        return q == 0 ? .hd1280x720 : .hd1920x1080
    }

    private func configureSession() throws {
        session.beginConfiguration()
        let target = preset(for: quality)
        if session.canSetSessionPreset(target) {
            session.sessionPreset = target
        }
        for input in session.inputs {
            session.removeInput(input)
        }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(for: .video) else {
            session.commitConfiguration()
            throw NSError(
                domain: "WatchCam",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "没有可用的摄像头。模拟器不支持摄像头，请使用真机运行。"]
            )
        }
        let input = try AVCaptureDeviceInput(device: device)
        if session.canAddInput(input) {
            session.addInput(input)
        }
        if !outputConfigured {
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            output.setSampleBufferDelegate(self, queue: frameQueue)
            if session.canAddOutput(output) {
                session.addOutput(output)
                outputConfigured = true
            }
        }
        session.commitConfiguration()
        applyOrientation()
    }

    private func applyOrientation() {
        if let output = session.outputs.compactMap({ $0 as? AVCaptureVideoDataOutput }).first,
           let conn = output.connection(with: .video),
           conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
    }

    // MARK: - 局域网服务

    private static let preferredPort: UInt16 = 8080

    private func startListener(port: UInt16 = CameraServer.preferredPort) {
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
            let l = try NWListener(using: params, on: endpointPort)
            l.service = NWListener.Service(name: UIDevice.current.name, type: "_watchcam._tcp")
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    let actual = l?.port?.rawValue ?? port
                    DispatchQueue.main.async {
                        self.port = actual
                        self.localIP = CameraServer.wifiAddress()
                    }
                case .failed(let error):
                    // 首选端口被占用时退回系统分配端口，保证网页总能打开
                    if port != 0 {
                        self.startListener(port: 0)
                    } else {
                        DispatchQueue.main.async {
                            self.lastError = error.localizedDescription
                        }
                    }
                default:
                    break
                }
            }
            l.start(queue: netQueue)
            netQueue.async {
                self.listener?.cancel()
                self.listener = l
            }
        } catch {
            if port != 0 {
                startListener(port: 0)
            } else {
                DispatchQueue.main.async {
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        pending[id] = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self = self, let conn = conn else { return }
            switch state {
            case .ready:
                self.receiveRequest(conn)
            case .failed, .cancelled:
                self.drop(conn)
            default:
                break
            }
        }
        conn.start(queue: netQueue)
    }

    private func receiveRequest(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            let id = ObjectIdentifier(conn)
            if self.pending[id] != nil {
                self.pending[id] = nil
            }
            if let data = data, !data.isEmpty {
                self.handleRequest(conn, data: data)
            } else if error != nil || isComplete {
                self.drop(conn)
            }
        }
    }

    /// 浏览器打开 `/` 返回网页，`/stream` 是 MJPEG 流，`/snapshot.jpg` 是单帧截图。
    private func handleRequest(_ conn: NWConnection, data: Data) {
        let path = CameraServer.path(from: String(decoding: data, as: UTF8.self))
        switch path {
        case "/", "/index.html":
            let html = CameraServer.pageHTML(name: UIDevice.current.name)
            respond(conn, status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8))
        case "/stream", "/mjpeg", "/video":
            let id = ObjectIdentifier(conn)
            clientsMap[id] = conn
            let count = clientsMap.count
            DispatchQueue.main.async {
                self.clients = count
            }
            sendHeader(to: conn)
        case "/snapshot.jpg":
            if let jpeg = latestJPEG {
                respond(conn, status: "200 OK", type: "image/jpeg", body: jpeg)
            } else {
                respond(conn, status: "503 Service Unavailable", type: "text/plain; charset=utf-8",
                        body: Data("画面尚未就绪，请稍后重试。".utf8))
            }
        case "/favicon.ico":
            respond(conn, status: "204 No Content", type: "image/x-icon", body: Data())
        default:
            respond(conn, status: "404 Not Found", type: "text/plain; charset=utf-8",
                    body: Data("Not Found".utf8))
        }
    }

    private func respond(_ conn: NWConnection, status: String, type: String, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { [weak self] _ in
            self?.drop(conn)
        })
    }

    private static func path(from request: String) -> String {
        let firstLine = request.components(separatedBy: "\r\n").first ?? request
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return "/" }
        var p = String(parts[1])
        if let q = p.firstIndex(of: "?") {
            p = String(p[..<q])
        }
        if p.isEmpty { p = "/" }
        return p
    }

    /// 取本机局域网 IPv4：优先 Wi-Fi (en0)，其次热点/有线桥接。
    static func wifiAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var found: [(name: String, ip: String)] = []
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let ifa = p.pointee
            if let addr = ifa.ifa_addr, Int32(addr.pointee.sa_family) == AF_INET {
                let flags = Int32(ifa.ifa_flags)
                if (flags & IFF_UP) != 0 && (flags & IFF_LOOPBACK) == 0 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        found.append((String(cString: ifa.ifa_name), String(cString: host)))
                    }
                }
            }
            ptr = ifa.ifa_next
        }
        let usable = found.filter { !$0.ip.hasPrefix("169.254.") }
        for name in ["en0", "en1", "en2", "bridge100", "bridge0"] {
            if let hit = usable.first(where: { $0.name == name }) {
                return hit.ip
            }
        }
        return usable.first?.ip
    }

    /// 局域网设备用浏览器打开 `/` 时看到的页面：深色取景框 + 实时画面 + 截图/全屏。
    static func pageHTML(name: String) -> String {
        let safeName = name
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return """
        <!doctype html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
        <meta name="apple-mobile-web-app-capable" content="yes">
        <meta name="theme-color" content="#0B0F14">
        <title>守望 Cam · \(safeName)</title>
        <style>
          *{box-sizing:border-box}
          html,body{margin:0;height:100%;background:#0B0F14;color:#F2F4F7;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif}
          body{display:flex;flex-direction:column}
          header{display:flex;align-items:center;gap:10px;padding:12px 16px;padding-top:max(12px,env(safe-area-inset-top))}
          .dot{width:8px;height:8px;border-radius:50%;background:#2DD4BF;box-shadow:0 0 0 4px rgba(45,212,191,.16);flex:none}
          .dot.off{background:#F04438;box-shadow:0 0 0 4px rgba(240,68,56,.16)}
          .title{font-size:14px;font-weight:600;letter-spacing:.01em}
          .sub{font-size:11px;color:#8A929E;margin-top:2px}
          .clock{margin-left:auto;font:500 12px/1 ui-monospace,SFMono-Regular,Menlo,monospace;color:#A3ACB9}
          #stage{flex:1;min-height:0;background:#000;display:flex;align-items:center;justify-content:center;position:relative}
          #stage img{width:100%;height:100%;object-fit:contain;display:block}
          #hint{position:absolute;font-size:13px;color:#A3ACB9}
          footer{display:flex;gap:10px;padding:12px 16px;padding-bottom:max(12px,env(safe-area-inset-bottom))}
          .btn{flex:1;display:flex;align-items:center;justify-content:center;height:44px;border-radius:13px;font-size:14px;font-weight:600;text-decoration:none;border:0;cursor:pointer;background:#1C2027;color:#F2F4F7;font-family:inherit}
          .btn.primary{background:#0FB5A5;color:#04211E}
        </style>
        </head>
        <body>
        <header>
          <span class="dot off" id="dot"></span>
          <div>
            <div class="title">守望 Cam · \(safeName)</div>
            <div class="sub" id="state">正在连接画面…</div>
          </div>
          <div class="clock" id="clock">--:--:--</div>
        </header>
        <div id="stage">
          <img id="v" alt="实时画面">
          <div id="hint">正在获取实时画面…</div>
        </div>
        <footer>
          <button class="btn" id="fs">全屏</button>
          <a class="btn" href="/snapshot.jpg" download="watchcam.jpg">截图</a>
          <button class="btn primary" id="re">重新连接</button>
        </footer>
        <script>
          var v = document.getElementById('v');
          var dot = document.getElementById('dot');
          var state = document.getElementById('state');
          var hint = document.getElementById('hint');
          var clock = document.getElementById('clock');
          var connected = false;
          function connect() {
            connected = false;
            dot.className = 'dot off';
            state.textContent = '正在连接画面…';
            hint.style.display = 'block';
            hint.textContent = '正在获取实时画面…';
            v.src = '/stream?t=' + Date.now();
            setTimeout(function () {
              if (!connected) {
                connected = true;
                dot.className = 'dot';
                state.textContent = '实时画面 · 局域网直连';
                hint.style.display = 'none';
              }
            }, 1800);
          }
          v.onerror = function () {
            connected = false;
            dot.className = 'dot off';
            state.textContent = '连接中断，正在重试…';
            hint.style.display = 'block';
            hint.textContent = '连接中断，正在重试…';
            setTimeout(connect, 1500);
          };
          document.getElementById('re').onclick = connect;
          document.getElementById('fs').onclick = function () {
            var el = document.documentElement;
            if (el.requestFullscreen) { el.requestFullscreen(); }
            else if (el.webkitRequestFullscreen) { el.webkitRequestFullscreen(); }
          };
          setInterval(function () {
            var d = new Date();
            clock.textContent = d.toTimeString().slice(0, 8);
          }, 1000);
          connect();
        </script>
        </body>
        </html>
        """
    }

    private func sendHeader(to conn: NWConnection) {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(header.utf8), completion: .idempotent)
        if let jpeg = latestJPEG {
            sendFrame(jpeg, to: conn)
        }
    }

    private func sendFrame(_ jpeg: Data, to conn: NWConnection) {
        var packet = Data()
        packet.append(Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8))
        packet.append(jpeg)
        packet.append(Data("\r\n".utf8))
        conn.send(content: packet, completion: .contentProcessed { [weak self] error in
            if error != nil {
                self?.drop(conn)
            }
        })
    }

    private func broadcast(_ jpeg: Data) {
        for (_, conn) in clientsMap {
            sendFrame(jpeg, to: conn)
        }
    }

    private func drop(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        pending[id] = nil
        if clientsMap.removeValue(forKey: id) != nil {
            let count = clientsMap.count
            DispatchQueue.main.async {
                self.clients = count
            }
        }
        conn.cancel()
    }
}

// MARK: - 视频帧处理

extension CameraServer: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let now = Date()
        guard now.timeIntervalSince(lastBroadcast) >= 0.12 else { return }
        lastBroadcast = now
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ci = CIImage(cvPixelBuffer: pixelBuffer)

        if motionEnabled && now.timeIntervalSince(lastMotionCheck) >= 0.3 {
            lastMotionCheck = now
            detectMotion(ci: ci, now: now)
        }

        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let image = UIImage(cgImage: cg)
        guard let jpeg = image.jpegData(compressionQuality: 0.55) else { return }

        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.latestJPEG = jpeg
            self.broadcast(jpeg)
            self.countFrame(now: now)
        }
    }

    private func countFrame(now: Date) {
        fpsFrames += 1
        let span = now.timeIntervalSince(fpsWindowStart)
        if span >= 1.0 {
            let value = Int(Double(fpsFrames) / span)
            fpsFrames = 0
            fpsWindowStart = now
            DispatchQueue.main.async {
                self.fps = value
            }
        }
    }

    private func detectMotion(ci: CIImage, now: Date) {
        let w = 32
        let h = 24
        let sx = CGFloat(w) / max(ci.extent.width, 1)
        let sy = CGFloat(h) / max(ci.extent.height, 1)
        let small = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
        var buf = [UInt8](repeating: 0, count: w * h)
        ciContext.render(
            small,
            toBitmap: &buf,
            rowBytes: w,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .L8,
            colorSpace: CGColorSpaceCreateDeviceGray()
        )
        let prev = prevLuma
        prevLuma = buf
        guard let prev = prev, prev.count == buf.count else { return }
        var sum = 0
        for i in 0..<buf.count {
            sum += abs(Int(buf[i]) - Int(prev[i]))
        }
        let diff = sum / buf.count
        guard diff > 16, now.timeIntervalSince(lastEventAt) > 8 else { return }
        lastEventAt = now
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return }
        let image = UIImage(cgImage: cg)
        DispatchQueue.main.async {
            self.events.insert(MotionEvent(date: now, image: image), at: 0)
            if self.events.count > 30 {
                self.events.removeLast()
            }
        }
    }
}
