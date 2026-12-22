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
                self.state = .idle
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

    private func startListener() {
        do {
            let params = NWParameters.tcp
            params.includePeerToPeer = true
            let l = try NWListener(using: params)
            l.service = NWListener.Service(name: UIDevice.current.name, type: "_watchcam._tcp")
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                if case .failed(let error) = state {
                    DispatchQueue.main.async {
                        self?.lastError = error.localizedDescription
                    }
                }
            }
            l.start(queue: netQueue)
            netQueue.async {
                self.listener = l
            }
        } catch {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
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
                self.clientsMap[id] = conn
                let count = self.clientsMap.count
                DispatchQueue.main.async {
                    self.clients = count
                }
                self.sendHeader(to: conn)
            } else if error != nil || isComplete {
                self.drop(conn)
            }
        }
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
