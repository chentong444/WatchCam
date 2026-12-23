import AVFoundation
import Combine
import CoreMedia
import Network
import UIKit

struct MotionEvent: Identifiable {
    let id = UUID()
    let date: Date
    let image: UIImage?
}

enum CameraState: Equatable {
    case idle
    /// 监听中，摄像头待机（无人观看，或观看端关闭了摄像头）
    case standby
    /// 正在采集（摄像头或麦克风）
    case running
    case denied
    case failed(String)
}

/// 把本机摄像头变成局域网内的 MJPEG 流，并通过 Bonjour 广播为 `_watchcam._tcp`。
///
/// 省电策略：`start()` 只启动监听，摄像头保持休眠；观看端连上 `/stream` 后才按需开启，
/// 最后一个观看端离开 1.2 秒后自动释放摄像头。观看端可通过 `/control` 切换镜头、变焦、
/// 开关摄像头与麦克风（麦克风默认关闭）。
final class CameraServer: NSObject, ObservableObject {
    @Published var state: CameraState = .idle
    @Published var clients: Int = 0
    @Published var fps: Int = 0
    @Published var events: [MotionEvent] = []
    @Published var motionEnabled: Bool = true
    @Published var quality: Int = 1
    /// 开始监控（进入待机）的时间
    @Published var startedAt: Date?
    /// 本次实际开启采集的时间（REC 计时）
    @Published var captureStartedAt: Date?
    @Published var lastError: String?
    /// 局域网网页访问端口（首选 8080，被占用时退回系统分配）
    @Published var port: UInt16 = 0
    /// 本机 Wi-Fi 地址，用于拼出 `http://<ip>:<port>/`
    @Published var localIP: String?
    /// 摄像头是否正在采集
    @Published var cameraOn: Bool = false
    /// 当前是否使用前置摄像头
    @Published var usingFront: Bool = false
    /// 当前变焦倍数与上限
    @Published var zoom: CGFloat = 1.0
    @Published var maxZoom: CGFloat = 5.0
    /// 麦克风是否正在采集（默认关闭，由观看端开启）
    @Published var micOn: Bool = false
    /// 麦克风权限等错误提示
    @Published var micError: String?
    /// 是否正在录像（网页端或手机端控制）
    @Published var recording: Bool = false
    @Published var recordingStartedAt: Date?
    @Published var recordingError: String?
    /// 已保存的录像列表（按时间倒序）
    @Published var recordings: [RecordingItem] = []

    let session = AVCaptureSession()

    var isMonitoring: Bool { state == .standby || state == .running }

    private let recorder = VideoRecorder()

    private let sessionQueue = DispatchQueue(label: "watchcam.session")
    private let frameQueue = DispatchQueue(label: "watchcam.frames")
    private let audioQueue = DispatchQueue(label: "watchcam.audio")
    private let netQueue = DispatchQueue(label: "watchcam.net")

    private var listener: NWListener?
    private var listenerFallbackWork: DispatchWorkItem?
    private var listenerGeneration = 0
    /// 是否接受观看端连接（netQueue 私有）：结束监控后保留监听器，但拒绝新的 /stream、/audio
    private var acceptingViewers = false
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var clientsMap: [ObjectIdentifier: NWConnection] = [:]
    private var audioClients: [ObjectIdentifier: NWConnection] = [:]
    /// 网页连接 → 网页实例 ID（/stream、/audio 带上，/state 心跳刷新）
    private var connCID: [ObjectIdentifier: String] = [:]
    private var cidConns: [String: Set<ObjectIdentifier>] = [:]
    private var cidLastSeen: [String: Date] = [:]
    private var cidSweepTimer: DispatchSourceTimer?

    // sessionQueue 私有状态
    private var monitoring = false
    private var viewerPresent = false
    private var cameraWanted = true
    private var micWanted = false
    private var recordingWanted = false
    private var frontDesired = false
    private var zoomDesired: CGFloat = 1.0
    private var currentPosition: AVCaptureDevice.Position = .back
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var viewerLeaveWork: DispatchWorkItem?
    private var viewerLeaveGeneration = 0

    private var audioConverter: AVAudioConverter?
    private var audioInFormat: AVAudioFormat?
    private let audioOutFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16000,
        channels: 1,
        interleaved: true
    )!

    private let ciContext = CIContext()
    private var latestJPEG: Data?
    private var lastBroadcast = Date.distantPast
    private var lastMotionCheck = Date.distantPast
    private var prevLuma: [UInt8]?
    private var lastEventAt = Date.distantPast

    private var fpsWindowStart = Date()
    private var fpsFrames = 0

    override init() {
        super.init()
        recorder.onError = { [weak self] message in
            guard let self = self else { return }
            self.recordingError = message
            self.recording = false
            self.recordingStartedAt = nil
            self.sessionQueue.async {
                self.recordingWanted = false
                self.rebuildSession()
            }
        }
        refreshRecordings()
    }

    // MARK: - 对外控制

    func start() {
        guard !isMonitoring else { return }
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
            guard let self = self else { return }
            self.monitoring = false
            self.viewerLeaveGeneration += 1
            self.viewerLeaveWork?.cancel()
            self.viewerLeaveWork = nil
            self.viewerPresent = false
            self.cameraWanted = true
            self.micWanted = false
            self.frontDesired = false
            self.zoomDesired = 1.0
            if self.recordingWanted || self.recorder.isRecording {
                self.recordingWanted = false
                self.recorder.stop { [weak self] url, _ in
                    guard let self = self else { return }
                    self.recording = false
                    self.recordingStartedAt = nil
                    if url != nil {
                        self.refreshRecordings()
                    }
                }
            }
            self.teardownSession()
        }
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.acceptingViewers = false
            self.listenerFallbackWork?.cancel()
            self.listenerFallbackWork = nil
            self.cidSweepTimer?.cancel()
            self.cidSweepTimer = nil
            // 关键：已就绪的监听器保留不销毁。有视频流时 /stream 长连接取消后底层
            // socket 释放较慢，若这里销毁监听器，重新开始时 8080 会被旧连接占住，
            // 重试失败就会退回随机端口。保留监听器，重新开始监控时直接复用，端口不变。
            if let l = self.listener, case .ready = l.state {
                // 保留监听
            } else {
                self.listenerGeneration += 1
                self.listener?.cancel()
                self.listener = nil
            }
            for (_, conn) in self.clientsMap { conn.cancel() }
            for (_, conn) in self.pending { conn.cancel() }
            for (_, conn) in self.audioClients { conn.cancel() }
            self.clientsMap.removeAll()
            self.pending.removeAll()
            self.audioClients.removeAll()
            self.connCID.removeAll()
            self.cidConns.removeAll()
            self.cidLastSeen.removeAll()
            self.latestJPEG = nil
            DispatchQueue.main.async {
                self.clients = 0
                self.fps = 0
                self.startedAt = nil
                self.captureStartedAt = nil
                self.cameraOn = false
                self.micOn = false
                self.micError = nil
                self.recording = false
                self.recordingStartedAt = nil
                self.recordingError = nil
                // port / localIP 保留：监听器还在，重新开始时地址不变
                self.state = .idle
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    /// 停止录像（手机端按钮 / 切后台时调用）。
    func stopRecording() {
        sessionQueue.async { [weak self] in
            guard let self = self, self.recordingWanted || self.recorder.isRecording else { return }
            self.recordingWanted = false
            self.recorder.stop { [weak self] url, _ in
                guard let self = self else { return }
                self.recording = false
                self.recordingStartedAt = nil
                if url != nil {
                    self.refreshRecordings()
                }
            }
            self.rebuildSession()
        }
    }

    /// 重新读取录像文件列表，并异步补全每段录像的时长。
    func refreshRecordings() {
        let items = RecordingStore.list()
        recordings = items
        for item in items {
            loadDuration(for: item)
        }
    }

    /// 删除一段录像。
    func deleteRecording(_ item: RecordingItem) {
        try? FileManager.default.removeItem(at: item.url)
        refreshRecordings()
    }

    private func loadDuration(for item: RecordingItem) {
        let url = item.url
        let id = item.id
        Task.detached(priority: .utility) { [weak self] in
            let asset = AVURLAsset(url: url)
            let time = (try? await asset.load(.duration)) ?? .zero
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite, seconds > 0 else { return }
            await MainActor.run {
                guard let self = self, let index = self.recordings.firstIndex(where: { $0.id == id }) else { return }
                self.recordings[index].duration = seconds
            }
        }
    }

    func setQuality(_ value: Int) {
        guard value != quality else { return }
        quality = value
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            if self.recordingWanted {
                // 画质切换会改变分辨率，先结束当前录像
                self.recordingWanted = false
                self.recorder.stop { [weak self] url, _ in
                    guard let self = self else { return }
                    self.recording = false
                    self.recordingStartedAt = nil
                    if url != nil {
                        self.refreshRecordings()
                    }
                }
            }
            let target = self.preset(for: value)
            self.session.beginConfiguration()
            if self.session.canSetSessionPreset(target) {
                self.session.sessionPreset = target
            }
            self.session.commitConfiguration()
            self.applyOrientation()
            self.applyZoom()
        }
    }

    // MARK: - 启动流程（只开监听，不开相机）

    private func begin() {
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.monitoring = true
            self.viewerPresent = false
            self.cameraWanted = true
            self.micWanted = false
            self.recordingWanted = false
            self.frontDesired = false
            self.zoomDesired = 1.0
        }
        DispatchQueue.main.async {
            self.state = .standby
            self.startedAt = Date()
            self.captureStartedAt = nil
            self.cameraOn = false
            self.micOn = false
            self.recording = false
            self.recordingStartedAt = nil
            self.recordingError = nil
            self.lastError = nil
            // 待机时也要保持前台亮屏，否则系统会挂起监听
            UIApplication.shared.isIdleTimerDisabled = true
            self.refreshRecordings()
        }
        ensureListener()
        startSweepTimer()
    }

    /// 开始监控时确保监听器可用：已就绪则直接复用（端口不变），否则才重新创建。
    private func ensureListener() {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.acceptingViewers = true
            if let l = self.listener, case .ready = l.state, self.port != 0 {
                // 复用现有监听器，只刷新一下 Wi-Fi 地址
                let ip = CameraServer.wifiAddress()
                DispatchQueue.main.async {
                    self.localIP = ip
                }
                return
            }
            self.startListener(port: CameraServer.preferredPort, attempt: 0)
        }
    }

    private func preset(for q: Int) -> AVCaptureSession.Preset {
        return q == 0 ? .hd1280x720 : .hd1920x1080
    }

    private func cameraDevice(front: Bool) -> AVCaptureDevice? {
        let position: AVCaptureDevice.Position = front ? .front : .back
        if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) {
            return device
        }
        let types: [AVCaptureDevice.DeviceType] = [.builtInDualWideCamera, .builtInDualCamera, .builtInTripleCamera]
        let discovery = AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: .video, position: position)
        if let device = discovery.devices.first {
            return device
        }
        return front ? nil : AVCaptureDevice.default(for: .video)
    }

    // MARK: - 采集会话（全部在 sessionQueue 上执行）

    /// 按当前意愿重建输入/输出：有人观看或正在录像且需要画面才开摄像头，需要声音才加麦克风。
    private func rebuildSession() {
        let wantVideo = (viewerPresent || recordingWanted) && cameraWanted
        let wantAudio = (viewerPresent || recordingWanted) && micWanted
        if !wantVideo && !wantAudio {
            teardownSession()
            return
        }

        session.beginConfiguration()
        let target = preset(for: quality)
        if session.canSetSessionPreset(target) {
            session.sessionPreset = target
        }

        // ---- 视频输入 ----
        let desiredPosition: AVCaptureDevice.Position = frontDesired ? .front : .back
        if wantVideo {
            if videoInput == nil || currentPosition != desiredPosition {
                if let old = videoInput {
                    session.removeInput(old)
                    videoInput = nil
                }
                if let device = cameraDevice(front: frontDesired),
                   let input = try? AVCaptureDeviceInput(device: device),
                   session.canAddInput(input) {
                    session.addInput(input)
                    videoInput = input
                    currentPosition = device.position
                }
            }
            if videoOutput == nil {
                let out = AVCaptureVideoDataOutput()
                out.alwaysDiscardsLateVideoFrames = true
                out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
                out.setSampleBufferDelegate(self, queue: frameQueue)
                if session.canAddOutput(out) {
                    session.addOutput(out)
                    videoOutput = out
                }
            }
        } else {
            if let old = videoInput {
                session.removeInput(old)
                videoInput = nil
            }
            if let out = videoOutput {
                session.removeOutput(out)
                videoOutput = nil
            }
        }

        // ---- 音频输入 ----
        if wantAudio {
            configureAudioSessionIfNeeded()
            if audioInput == nil {
                if let device = AVCaptureDevice.default(for: .audio),
                   let input = try? AVCaptureDeviceInput(device: device),
                   session.canAddInput(input) {
                    session.addInput(input)
                    audioInput = input
                }
            }
            if audioOutput == nil {
                let out = AVCaptureAudioDataOutput()
                out.setSampleBufferDelegate(self, queue: audioQueue)
                if session.canAddOutput(out) {
                    session.addOutput(out)
                    audioOutput = out
                }
            }
        } else {
            if let old = audioInput {
                session.removeInput(old)
                audioInput = nil
            }
            if let out = audioOutput {
                session.removeOutput(out)
                audioOutput = nil
            }
        }

        session.commitConfiguration()

        if videoInput != nil || audioInput != nil {
            if !session.isRunning {
                session.startRunning()
            }
            if videoInput != nil {
                applyOrientation()
            }
            applyZoom()
        } else if session.isRunning {
            session.stopRunning()
        }

        let videoReady = videoInput != nil
        let audioReady = audioInput != nil
        let front = currentPosition == .front
        let maxZ: CGFloat = {
            if let device = videoInput?.device {
                return min(device.activeFormat.videoMaxZoomFactor, 5.0)
            }
            return 5.0
        }()
        let zoomNow = videoReady ? zoomDesired : 1.0
        let stillMonitoring = monitoring

        DispatchQueue.main.async {
            self.cameraOn = videoReady
            self.micOn = audioReady
            self.usingFront = front
            self.maxZoom = maxZ
            self.zoom = zoomNow
            if audioReady {
                self.micError = nil
            }
            if videoReady || audioReady {
                if self.captureStartedAt == nil {
                    self.captureStartedAt = Date()
                }
                self.state = .running
            } else if stillMonitoring {
                self.captureStartedAt = nil
                self.fps = 0
                self.state = .standby
            }
        }
    }

    private func teardownSession() {
        let wasRunning = session.isRunning
        session.beginConfiguration()
        if let old = videoInput {
            session.removeInput(old)
            videoInput = nil
        }
        if let old = audioInput {
            session.removeInput(old)
            audioInput = nil
        }
        if let out = videoOutput {
            session.removeOutput(out)
            videoOutput = nil
        }
        if let out = audioOutput {
            session.removeOutput(out)
            audioOutput = nil
        }
        session.commitConfiguration()
        if wasRunning {
            session.stopRunning()
        }
        zoomDesired = 1.0
        let stillMonitoring = monitoring

        frameQueue.async { [weak self] in
            self?.prevLuma = nil
        }
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.closeAudioClients()
            self.latestJPEG = nil
        }
        DispatchQueue.main.async {
            self.cameraOn = false
            self.micOn = false
            self.zoom = 1.0
            self.fps = 0
            self.captureStartedAt = nil
            if stillMonitoring {
                self.state = .standby
            }
        }
    }

    private func configureAudioSessionIfNeeded() {
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth])
        try? audioSession.setActive(true)
    }

    private func applyOrientation() {
        guard let output = videoOutput,
              let conn = output.connection(with: .video) else { return }
        if conn.isVideoOrientationSupported {
            conn.videoOrientation = .portrait
        }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = currentPosition == .front
        }
    }

    private func applyZoom() {
        guard let device = videoInput?.device else { return }
        let maxZ = min(device.activeFormat.videoMaxZoomFactor, 5.0)
        let target = max(1.0, min(zoomDesired, maxZ))
        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = target
            device.unlockForConfiguration()
        } catch {
            return
        }
        zoomDesired = target
        DispatchQueue.main.async {
            self.zoom = target
            self.maxZoom = maxZ
        }
    }

    // MARK: - 观看端状态切换

    /// 必须在 sessionQueue 上调用
    private func setViewerPresent(_ present: Bool) {
        viewerLeaveWork?.cancel()
        viewerLeaveWork = nil
        if present {
            let wasPresent = viewerPresent
            viewerLeaveGeneration += 1
            viewerPresent = true
            if !wasPresent {
                // 新的一次观看会话：恢复默认的采集意愿（页面重连时保留当前镜头/变焦）；
                // 录像中保持当前镜头/变焦，避免画面突变。
                if !recordingWanted {
                    cameraWanted = true
                    micWanted = false
                    frontDesired = false
                    zoomDesired = 1.0
                }
                DispatchQueue.main.async {
                    self.micError = nil
                }
            }
            rebuildSession()
        } else {
            guard viewerPresent else { return }
            // 留 1.2 秒宽限，避免页面刷新/重连时反复开关相机；
            // 期间若又有观看端连上，setViewerPresent(true) 会取消这个任务并递增 generation。
            viewerLeaveGeneration += 1
            let generation = viewerLeaveGeneration
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.viewerLeaveGeneration == generation else { return }
                self.viewerPresent = false
                if !self.recordingWanted {
                    self.cameraWanted = true
                    self.micWanted = false
                    self.frontDesired = false
                    self.zoomDesired = 1.0
                }
                self.rebuildSession()
            }
            viewerLeaveWork = work
            sessionQueue.asyncAfter(deadline: .now() + 1.2, execute: work)
        }
    }

    // MARK: - 局域网服务

    private static let preferredPort: UInt16 = 8080

    /// 监听器统一在 netQueue 上创建并持有。结束监控后马上重新开始时，旧的监听器/连接
    /// 还没完全释放，8080 端口可能短暂处于 TIME_WAIT 或仍被占用。
    /// 这里开启 allowLocalEndpointReuse（等价于 SO_REUSEADDR），并在同一端口上重试若干次，
    /// 保证重启后地址与二维码不变；只有 8080 确实被其他程序长期占用时才退回系统分配端口。
    private func startListener(port: UInt16 = CameraServer.preferredPort, attempt: Int = 0) {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.listenerFallbackWork?.cancel()
            self.listenerFallbackWork = nil
            self.listenerGeneration += 1
            let generation = self.listenerGeneration
            self.listener?.cancel()
            self.listener = nil
            do {
                let params = NWParameters.tcp
                params.includePeerToPeer = true
                params.allowLocalEndpointReuse = true
                let endpointPort = NWEndpoint.Port(rawValue: port) ?? .any
                let l = try NWListener(using: params, on: endpointPort)
                l.service = NWListener.Service(name: UIDevice.current.name, type: "_watchcam._tcp")
                l.newConnectionHandler = { [weak self] conn in
                    self?.accept(conn)
                }
                l.stateUpdateHandler = { [weak self, weak l] state in
                    guard let self = self, let l = l, self.listenerGeneration == generation else { return }
                    switch state {
                    case .ready:
                        self.listenerFallbackWork?.cancel()
                        self.listenerFallbackWork = nil
                        let actual = l.port?.rawValue ?? port
                        DispatchQueue.main.async {
                            self.port = actual
                            self.localIP = CameraServer.wifiAddress()
                        }
                    case .waiting(let error):
                        self.handleListenerUnavailable(port: port, attempt: attempt, error: error)
                    case .failed(let error):
                        self.handleListenerUnavailable(port: port, attempt: attempt, error: error)
                    default:
                        break
                    }
                }
                self.listener = l
                l.start(queue: self.netQueue)
            } catch {
                self.handleListenerUnavailable(port: port, attempt: attempt, error: nil)
            }
        }
    }

    /// 端口暂时不可用：优先在同一端口重试（保留 8080 地址），多次失败后才回退到系统分配端口。
    /// 必须在 netQueue 上调用。
    private func handleListenerUnavailable(port: UInt16, attempt: Int, error: NWError?) {
        if port != 0 {
            if attempt < 12 {
                // 递增 generation，忽略旧 listener 后续的状态回调
                listenerGeneration += 1
                listener?.cancel()
                listener = nil
                let scheduledGeneration = listenerGeneration
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, self.listenerGeneration == scheduledGeneration else { return }
                    self.listenerFallbackWork = nil
                    self.startListener(port: port, attempt: attempt + 1)
                }
                listenerFallbackWork?.cancel()
                listenerFallbackWork = work
                netQueue.asyncAfter(deadline: .now() + 0.35, execute: work)
                return
            }
            // 重试多次仍不可用（8080 被其他程序占用），退回系统分配端口
            listenerGeneration += 1
            listener?.cancel()
            listener = nil
            startListener(port: 0, attempt: 0)
            return
        }
        if let error = error {
            DispatchQueue.main.async {
                self.lastError = error.localizedDescription
            }
        }
    }

    // MARK: - 观看端存活检测（兜底）

    private func startSweepTimer() {
        netQueue.async { [weak self] in
            guard let self = self else { return }
            self.cidSweepTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.netQueue)
            timer.schedule(deadline: .now() + 3, repeating: 3)
            timer.setEventHandler { [weak self] in
                self?.sweepStaleClients()
            }
            self.cidSweepTimer = timer
            timer.resume()
        }
    }

    /// 兜底清理：网页每秒轮询 `/state` 刷新心跳；长时间没有心跳（例如浏览器异常退出、
    /// FIN 与 /leave 都没送达）就认为页面已关闭，主动断开它的 `/stream`、`/audio`。
    /// 阈值取 90 秒：浏览器对后台标签页会把定时器节流到约 1 分钟一次，避免误杀仍开着的页面。
    private func sweepStaleClients() {
        let now = Date()
        var stale: [NWConnection] = []
        for (id, cid) in connCID {
            guard let last = cidLastSeen[cid], now.timeIntervalSince(last) > 90 else { continue }
            if let conn = clientsMap[id] ?? audioClients[id] {
                stale.append(conn)
            }
        }
        for conn in stale {
            drop(conn)
        }
        let orphan = cidLastSeen.keys.filter { cidConns[$0] == nil }
        for cid in orphan {
            cidLastSeen.removeValue(forKey: cid)
        }
    }

    /// 收到网页 `pagehide` 的 `/leave` 通知后，立即断开该页面实例的所有连接。
    private func closeCID(_ cid: String) {
        guard let ids = cidConns[cid] else { return }
        for id in ids {
            if let conn = clientsMap[id] ?? audioClients[id] {
                drop(conn)
            } else {
                connCID.removeValue(forKey: id)
            }
        }
        cidConns.removeValue(forKey: cid)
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

    /// 累积读取直到拿到完整请求头（`\r\n\r\n`）再解析，避免请求被 TCP 分片时
    /// `/stream?cid=...` 里的 cid 被截断，导致该连接无法被 `/leave` 与心跳清理追踪。
    private func receiveRequest(_ conn: NWConnection, buffer: Data = Data()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            let id = ObjectIdentifier(conn)
            var buf = buffer
            if let data = data, !data.isEmpty {
                buf.append(data)
            }
            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.pending[id] = nil
                self.handleRequest(conn, data: buf.subdata(in: 0..<headerEnd.upperBound))
                return
            }
            if isComplete || error != nil || buf.count > 16384 {
                // 没等到完整请求头就断开了，或请求异常过大
                self.pending[id] = nil
                self.drop(conn)
                return
            }
            self.receiveRequest(conn, buffer: buf)
        }
    }

    /// 浏览器打开 `/` 返回网页，`/stream` 是 MJPEG 流，`/audio` 是 PCM 音频，
    /// `/snapshot.jpg` 是单帧截图，`/state` 查询状态，`/control` 控制镜头/摄像头/麦克风。
    private func handleRequest(_ conn: NWConnection, data: Data) {
        let req = CameraServer.parseRequest(String(decoding: data, as: UTF8.self))
        switch req.path {
        case "/", "/index.html":
            let html = CameraServer.pageHTML(name: UIDevice.current.name)
            respond(conn, status: "200 OK", type: "text/html; charset=utf-8", body: Data(html.utf8))
        case "/stream", "/mjpeg", "/video":
            guard acceptingViewers else {
                respond(conn, status: "503 Service Unavailable", type: "text/plain; charset=utf-8",
                        body: Data("监控已停止".utf8))
                return
            }
            let id = ObjectIdentifier(conn)
            let cid = req.query["cid"] ?? ""
            if !cid.isEmpty {
                // 同一页面重连时，先关掉它之前的 stream 连接，避免僵尸连接
                let olds = (cidConns[cid] ?? []).filter { $0 != id && clientsMap[$0] != nil }
                for old in olds {
                    if let oldConn = clientsMap[old] {
                        drop(oldConn)
                    }
                }
                connCID[id] = cid
                cidConns[cid, default: []].insert(id)
                cidLastSeen[cid] = Date()
            }
            let wasEmpty = clientsMap.isEmpty
            clientsMap[id] = conn
            let count = clientsMap.count
            DispatchQueue.main.async {
                self.clients = count
            }
            if wasEmpty {
                sessionQueue.async { [weak self] in
                    self?.setViewerPresent(true)
                }
            }
            sendHeader(to: conn)
            watchForClose(conn)
        case "/audio":
            guard acceptingViewers else {
                respond(conn, status: "503 Service Unavailable", type: "text/plain; charset=utf-8",
                        body: Data("监控已停止".utf8))
                return
            }
            let id = ObjectIdentifier(conn)
            let cid = req.query["cid"] ?? ""
            if !cid.isEmpty {
                connCID[id] = cid
                cidConns[cid, default: []].insert(id)
                cidLastSeen[cid] = Date()
            }
            audioClients[id] = conn
            let header = "HTTP/1.1 200 OK\r\nContent-Type: audio/L16;rate=16000;channels=1\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(header.utf8), completion: .idempotent)
            watchForClose(conn)
        case "/snapshot.jpg":
            if let jpeg = latestJPEG {
                respond(conn, status: "200 OK", type: "image/jpeg", body: jpeg)
            } else {
                respond(conn, status: "503 Service Unavailable", type: "text/plain; charset=utf-8",
                        body: Data("画面尚未就绪，请稍后重试。".utf8))
            }
        case "/state":
            if let cid = req.query["cid"], !cid.isEmpty {
                cidLastSeen[cid] = Date()
            }
            respond(conn, status: "200 OK", type: "application/json; charset=utf-8", body: stateData())
        case "/leave":
            if let cid = req.query["cid"], !cid.isEmpty {
                closeCID(cid)
            }
            respond(conn, status: "204 No Content", type: "text/plain; charset=utf-8", body: Data())
        case "/control":
            handleControl(conn, query: req.query)
        case "/recordings":
            respond(conn, status: "200 OK", type: "application/json; charset=utf-8", body: recordingsData())
        case "/recording":
            let name = req.query["name"] ?? ""
            guard CameraServer.isSafeRecordingName(name) else {
                respond(conn, status: "400 Bad Request", type: "text/plain; charset=utf-8",
                        body: Data("文件名无效".utf8))
                return
            }
            let url = VideoRecorder.directory.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else {
                respond(conn, status: "404 Not Found", type: "text/plain; charset=utf-8",
                        body: Data("录像不存在".utf8))
                return
            }
            sendFile(conn, url: url, downloadName: name)
        case "/favicon.ico":
            respond(conn, status: "204 No Content", type: "image/x-icon", body: Data())
        default:
            respond(conn, status: "404 Not Found", type: "text/plain; charset=utf-8",
                    body: Data("Not Found".utf8))
        }
    }

    private func handleControl(_ conn: NWConnection, query: [String: String]) {
        guard acceptingViewers else {
            respondJSON(conn, ok: false, error: "监控已停止")
            return
        }
        let action = query["action"] ?? ""
        switch action {
        case "flip":
            if recorder.isRecording {
                respondJSON(conn, ok: false, error: "录像中无法切换镜头，请先结束录像")
                return
            }
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                self.frontDesired.toggle()
                self.zoomDesired = 1.0
                self.rebuildSession()
            }
            respondJSON(conn, ok: true)
        case "zoom":
            let value = CGFloat(Double(query["value"] ?? "") ?? 1.0)
            sessionQueue.async { [weak self] in
                guard let self = self, self.videoInput != nil else { return }
                self.zoomDesired = max(1.0, min(value, 5.0))
                self.applyZoom()
            }
            respondJSON(conn, ok: true)
        case "camera":
            let on = (query["on"] ?? "1") != "0"
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                self.cameraWanted = on
                if !on && self.recordingWanted {
                    // 关闭摄像头时自动结束录像
                    self.recordingWanted = false
                    self.recorder.stop { [weak self] url, _ in
                        guard let self = self else { return }
                        self.recording = false
                        self.recordingStartedAt = nil
                        if url != nil {
                            self.refreshRecordings()
                        }
                    }
                }
                self.rebuildSession()
            }
            respondJSON(conn, ok: true)
        case "record":
            let on = (query["on"] ?? "1") != "0"
            if on {
                sessionQueue.async { [weak self] in
                    guard let self = self else { return }
                    if self.recordingWanted {
                        self.netQueue.async { self.respondJSON(conn, ok: true) }
                        return
                    }
                    guard self.monitoring else {
                        self.netQueue.async { self.respondJSON(conn, ok: false, error: "监控已停止") }
                        return
                    }
                    guard self.videoInput != nil else {
                        self.netQueue.async { self.respondJSON(conn, ok: false, error: "请先打开摄像头再录像") }
                        return
                    }
                    self.recordingWanted = true
                    let includeAudio = self.micWanted && self.audioInput != nil
                    self.recorder.start(includeAudio: includeAudio)
                    DispatchQueue.main.async {
                        self.recording = true
                        self.recordingStartedAt = Date()
                        self.recordingError = nil
                    }
                    self.netQueue.async { self.respondJSON(conn, ok: true) }
                }
            } else {
                sessionQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.recordingWanted = false
                    self.recorder.stop { [weak self] url, _ in
                        guard let self = self else { return }
                        self.recording = false
                        self.recordingStartedAt = nil
                        if url != nil {
                            self.refreshRecordings()
                        }
                        self.netQueue.async { self.respondJSON(conn, ok: true) }
                    }
                    self.rebuildSession()
                }
            }
        case "mic":
            let on = (query["on"] ?? "1") != "0"
            if on {
                enableMic(conn: conn)
            } else {
                sessionQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.micWanted = false
                    self.rebuildSession()
                }
                respondJSON(conn, ok: true)
            }
        default:
            respondJSON(conn, ok: false, error: "未知操作")
        }
    }

    private func enableMic(conn: NWConnection) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            DispatchQueue.main.async {
                self.micError = nil
            }
            sessionQueue.async { [weak self] in
                guard let self = self else { return }
                self.micWanted = true
                self.rebuildSession()
            }
            respondJSON(conn, ok: true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                guard let self = self else { return }
                if granted {
                    DispatchQueue.main.async {
                        self.micError = nil
                    }
                    self.sessionQueue.async {
                        self.micWanted = true
                        self.rebuildSession()
                    }
                } else {
                    DispatchQueue.main.async {
                        self.micError = "麦克风权限被拒绝，请在手机「设置 > 守望 Cam」中开启"
                    }
                }
            }
            respondJSON(conn, ok: true)
        default:
            DispatchQueue.main.async {
                self.micError = "麦克风权限被拒绝，请在手机「设置 > 守望 Cam」中开启"
            }
            respondJSON(conn, ok: false, error: "麦克风权限被拒绝")
        }
    }

    private func stateData() -> Data {
        var dict: [String: Any] = [:]
        DispatchQueue.main.sync {
            dict = [
                "monitoring": self.isMonitoring,
                "cameraOn": self.cameraOn,
                "micOn": self.micOn,
                "front": self.usingFront,
                "zoom": Double(self.zoom),
                "maxZoom": Double(self.maxZoom),
                "viewers": self.clients,
                "fps": self.fps,
                "micError": self.micError ?? "",
                "recording": self.recording,
                "recSeconds": self.recordingStartedAt.map { Int(max(0, Date().timeIntervalSince($0))) } ?? 0,
                "recError": self.recordingError ?? ""
            ]
        }
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{}".utf8)
    }

    private func respondJSON(_ conn: NWConnection, ok: Bool, error: String? = nil) {
        var dict: [String: Any] = ["ok": ok]
        if let error = error {
            dict["error"] = error
        }
        let body = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{\"ok\":false}".utf8)
        respond(conn, status: ok ? "200 OK" : "400 Bad Request", type: "application/json; charset=utf-8", body: body)
    }

    // MARK: - 录像文件下载

    private static func isSafeRecordingName(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 128, name.hasSuffix(".mp4") else { return false }
        if name.contains("/") || name.contains("\\") || name.contains("..") { return false }
        return true
    }

    /// 列出录像目录里的 mp4 文件（按修改时间倒序）。
    private func recordingsData() -> Data {
        let dir = VideoRecorder.directory
        var items: [[String: Any]] = []
        if let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            let files = urls.filter { $0.pathExtension.lowercased() == "mp4" }
            for url in files {
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = values?.fileSize ?? 0
                let date = values?.contentModificationDate ?? Date.distantPast
                items.append([
                    "name": url.lastPathComponent,
                    "size": size,
                    "mtime": Int(date.timeIntervalSince1970)
                ])
            }
            items.sort { (($0["mtime"] as? Int) ?? 0) > (($1["mtime"] as? Int) ?? 0) }
        }
        let dict: [String: Any] = ["items": items]
        return (try? JSONSerialization.data(withJSONObject: dict)) ?? Data("{\"items\":[]}".utf8)
    }

    /// 分块发送文件（避免把整段录像一次性读进内存）。
    private func sendFile(_ conn: NWConnection, url: URL, downloadName: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: url) else {
            respond(conn, status: "404 Not Found", type: "text/plain; charset=utf-8", body: Data("录像不存在".utf8))
            return
        }
        let size = number.int64Value
        var head = "HTTP/1.1 200 OK\r\n"
        head += "Content-Type: video/mp4\r\n"
        head += "Content-Length: \(size)\r\n"
        head += "Content-Disposition: attachment; filename=\"\(downloadName)\"\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                self?.drop(conn)
                return
            }
            self?.sendFileChunk(conn, handle: handle, remaining: size)
        })
    }

    private func sendFileChunk(_ conn: NWConnection, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            drop(conn)
            return
        }
        let chunkSize = Int(min(remaining, 256 * 1024))
        guard let chunk = try? handle.read(upToCount: chunkSize), !chunk.isEmpty else {
            try? handle.close()
            drop(conn)
            return
        }
        conn.send(content: chunk, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                self?.drop(conn)
                return
            }
            self?.sendFileChunk(conn, handle: handle, remaining: remaining - Int64(chunk.count))
        })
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

    private static func parseRequest(_ request: String) -> (path: String, query: [String: String]) {
        let firstLine = request.components(separatedBy: "\r\n").first ?? request
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return ("/", [:]) }
        var raw = String(parts[1])
        var query: [String: String] = [:]
        if let qIndex = raw.firstIndex(of: "?") {
            let qs = String(raw[raw.index(after: qIndex)...])
            raw = String(raw[..<qIndex])
            for pair in qs.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 {
                    query[kv[0]] = kv[1].removingPercentEncoding ?? kv[1]
                } else if kv.count == 1 {
                    query[kv[0]] = ""
                }
            }
        }
        return (raw.isEmpty ? "/" : raw, query)
    }

    /// 持续读取以便及时感知观看端断开（摄像头关闭时没有帧可发，只能靠 FIN 判断）。
    private func watchForClose(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self, weak conn] _, _, isComplete, error in
            guard let self = self, let conn = conn else { return }
            if isComplete || error != nil {
                self.drop(conn)
            } else {
                self.watchForClose(conn)
            }
        }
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

    /// 局域网设备用浏览器打开 `/` 时看到的页面：深色取景框 + 实时画面 + 镜头/变焦/摄像头/麦克风控制。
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
          *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
          html,body{margin:0;height:100%;background:#0B0F14;color:#F2F4F7;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;overflow-x:hidden}
          body{display:flex;flex-direction:column}
          header{display:flex;align-items:center;gap:10px;padding:12px 16px;padding-top:max(12px,env(safe-area-inset-top))}
          .who{min-width:0;flex:1}
          .dot{width:8px;height:8px;border-radius:50%;background:#2DD4BF;box-shadow:0 0 0 4px rgba(45,212,191,.16);flex:none}
          .dot.off{background:#F04438;box-shadow:0 0 0 4px rgba(240,68,56,.16)}
          .title{font-size:14px;font-weight:600;letter-spacing:.01em;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
          .sub{font-size:11px;color:#8A929E;margin-top:2px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
          .clock{font:500 12px/1 ui-monospace,SFMono-Regular,Menlo,monospace;color:#A3ACB9;flex:none}
          .icon-btn{width:44px;height:44px;border-radius:13px;border:0;background:#1C2027;color:#F2F4F7;display:flex;align-items:center;justify-content:center;cursor:pointer;flex:none}
          .icon-btn svg{width:18px;height:18px}
          #stage{flex:1;min-height:0;background:#000;display:flex;align-items:center;justify-content:center;position:relative;overflow:hidden}
          #stage img{width:100%;height:100%;object-fit:contain;display:block}
          #hint{position:absolute;font-size:13px;color:#A3ACB9}
          #off{position:absolute;inset:0;display:none;flex-direction:column;align-items:center;justify-content:center;gap:8px;background:radial-gradient(circle at 50% 40%,#141B23,#070A0E 70%);text-align:center;padding:24px}
          #off.show{display:flex}
          #off .ic{width:56px;height:56px;border-radius:18px;background:#161B22;display:flex;align-items:center;justify-content:center;color:#8A929E;margin-bottom:4px}
          #off .ic svg{width:26px;height:26px}
          #offTitle{font-size:15px;font-weight:600}
          #offText{font-size:12px;color:#8A929E}
          #offBtn{margin-top:8px;height:44px;padding:0 22px;border-radius:13px;border:0;background:#0FB5A5;color:#04211E;font-size:14px;font-weight:700;font-family:inherit;cursor:pointer}
          #toast{position:absolute;left:16px;right:16px;bottom:14px;background:rgba(240,68,56,.94);color:#fff;font-size:12.5px;padding:10px 14px;border-radius:12px;opacity:0;transform:translateY(8px);transition:opacity .2s,transform .2s;pointer-events:none;text-align:center}
          #toast.show{opacity:1;transform:none}
          footer{padding:10px 16px;padding-bottom:max(12px,env(safe-area-inset-bottom));display:flex;flex-direction:column;gap:10px;background:#0E1218}
          #dock{display:grid;grid-template-columns:repeat(4,1fr);gap:8px}
          .ctl{display:flex;flex-direction:column;align-items:center;justify-content:center;gap:3px;height:62px;border-radius:15px;border:1px solid rgba(255,255,255,.06);background:#1C2027;color:#F2F4F7;font-family:inherit;cursor:pointer;padding:0;transition:background .15s,border-color .15s,transform .1s}
          .ctl svg{width:20px;height:20px}
          .ctl .lbl{font-size:12px;font-weight:600;line-height:1.1;white-space:nowrap}
          .ctl .val{font-size:10px;color:#8A929E;line-height:1.1;white-space:nowrap}
          .ctl.active{background:rgba(45,212,191,.14);border-color:rgba(45,212,191,.38);color:#5EEAD4}
          .ctl.active .val{color:#8FD9CF}
          .ctl:active{transform:scale(.97)}
          .ctl.rec .ic-stop{display:none}
          .ctl.rec.on{background:rgba(240,68,56,.16);border-color:rgba(240,68,56,.5);color:#FF8A80}
          .ctl.rec.on .ic-rec{display:none}
          .ctl.rec.on .ic-stop{display:block}
          .ctl.rec.on .val{color:#FFB4AB}
          @keyframes recpulse{0%,100%{opacity:1}50%{opacity:.4}}
          #recBadge{position:absolute;top:12px;left:12px;display:none;align-items:center;gap:7px;padding:7px 11px;border-radius:999px;background:rgba(10,12,16,.72);border:1px solid rgba(240,68,56,.55);color:#FFD5D0;font:600 11.5px/1 ui-monospace,SFMono-Regular,Menlo,monospace;backdrop-filter:blur(8px);-webkit-backdrop-filter:blur(8px);pointer-events:none}
          #recBadge.show{display:flex}
          #recBadge .rdot{width:8px;height:8px;border-radius:50%;background:#FF5A4E;animation:recpulse 1.4s ease-in-out infinite}
          #row{display:flex;gap:8px;align-items:center}
          .zoombar{display:flex;align-items:center;gap:9px;height:44px;padding:0 12px;border-radius:13px;border:1px solid rgba(255,255,255,.06);background:#1C2027;transition:opacity .15s}
          .zoombar.off{opacity:.5}
          .zend{font:600 11px/1 ui-monospace,SFMono-Regular,Menlo,monospace;color:#8A929E;flex:none}
          .znow{min-width:46px;text-align:center;font:600 12px/1 ui-monospace,SFMono-Regular,Menlo,monospace;color:#5EEAD4;background:rgba(45,212,191,.12);border-radius:8px;padding:6px 5px;flex:none}
          .zoombar input[type=range]{-webkit-appearance:none;appearance:none;flex:1;min-width:0;height:30px;margin:0;background:transparent;cursor:pointer;touch-action:pan-y}
          .zoombar input[type=range]:focus{outline:none}
          .zoombar input[type=range]::-webkit-slider-runnable-track{height:4px;border-radius:2px;background:linear-gradient(to right,#2DD4BF var(--fill,0%),#2E3540 var(--fill,0%))}
          .zoombar input[type=range]::-webkit-slider-thumb{-webkit-appearance:none;width:22px;height:22px;margin-top:-9px;border-radius:50%;background:#F2F4F7;border:3px solid #0FB5A5;box-shadow:0 2px 8px rgba(0,0,0,.45)}
          .zoombar input[type=range]::-moz-range-track{height:4px;border-radius:2px;background:#2E3540}
          .zoombar input[type=range]::-moz-range-progress{height:4px;border-radius:2px;background:#2DD4BF}
          .zoombar input[type=range]::-moz-range-thumb{width:16px;height:16px;border-radius:50%;background:#F2F4F7;border:3px solid #0FB5A5}
          .zoombar input[type=range]:disabled{cursor:default}
          .btn{flex:1;display:flex;align-items:center;justify-content:center;gap:6px;height:44px;padding:0 10px;border-radius:13px;font-size:13px;font-weight:600;text-decoration:none;border:0;cursor:pointer;background:#1C2027;color:#F2F4F7;font-family:inherit;transition:transform .1s}
          .btn svg{width:16px;height:16px}
          .btn:active{transform:scale(.97)}
          #sheet{position:fixed;inset:0;z-index:30;display:none;align-items:flex-end;justify-content:center;background:rgba(3,6,10,.62);backdrop-filter:blur(3px);-webkit-backdrop-filter:blur(3px)}
          #sheet.show{display:flex}
          .sheet-card{width:100%;max-width:520px;max-height:72vh;display:flex;flex-direction:column;background:#141A21;border:1px solid rgba(255,255,255,.08);border-radius:22px 22px 0 0;padding-bottom:env(safe-area-inset-bottom)}
          .sheet-head{display:flex;align-items:center;justify-content:space-between;padding:16px 18px 10px}
          .sheet-head b{font-size:15px;font-weight:700}
          .sheet-close{border:0;background:transparent;color:#5EEAD4;font-size:13px;font-weight:600;font-family:inherit;cursor:pointer;padding:8px 4px}
          .reclist{overflow-y:auto;-webkit-overflow-scrolling:touch;padding:0 14px 16px;display:flex;flex-direction:column;gap:8px}
          .rec-item{display:flex;align-items:center;gap:10px;padding:10px;background:#1C2027;border:1px solid rgba(255,255,255,.05);border-radius:14px}
          .rec-ic{width:38px;height:38px;border-radius:11px;background:rgba(45,212,191,.12);color:#5EEAD4;display:flex;align-items:center;justify-content:center;flex:none}
          .rec-ic svg{width:17px;height:17px}
          .rec-meta{min-width:0;flex:1}
          .rec-name{font-size:13px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
          .rec-sub{font-size:11px;color:#8A929E;margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
          .rec-dl{flex:none;height:36px;padding:0 14px;border-radius:10px;background:rgba(45,212,191,.14);color:#5EEAD4;font-size:12.5px;font-weight:700;text-decoration:none;display:flex;align-items:center}
          .rec-empty{padding:28px 16px 36px;text-align:center;color:#8A929E;font-size:12.5px;line-height:1.7}
          @media (min-width:720px){
            body{align-items:center}
            body>*{width:100%;max-width:720px}
            footer{background:transparent}
            #sheet{align-items:center}
            .sheet-card{border-radius:20px;padding-bottom:0;max-height:70vh}
          }
        </style>
        </head>
        <body>
        <header>
          <span class="dot off" id="dot"></span>
          <div class="who">
            <div class="title">守望 Cam · \(safeName)</div>
            <div class="sub" id="state">正在连接画面…</div>
          </div>
          <button class="icon-btn" id="recsBtn" title="录像文件" aria-label="录像文件">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="3"/><path d="M7 5v14"/><path d="M11 9.5l4.5 2.5-4.5 2.5z" fill="currentColor" stroke="none"/></svg>
          </button>
          <button class="icon-btn" id="re" title="重新连接" aria-label="重新连接">
            <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M21 12a9 9 0 1 1-2.64-6.36"/><path d="M21 3v6h-6"/></svg>
          </button>
          <div class="clock" id="clock">--:--:--</div>
        </header>
        <div id="stage">
          <img id="v" alt="实时画面">
          <div id="hint">正在获取实时画面…</div>
          <div id="recBadge"><span class="rdot"></span><span>REC</span><span id="recTime">00:00</span></div>
          <div id="off">
            <div class="ic">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M16 16v1a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V7a2 2 0 0 1 2-2h2"/><path d="M10.5 5H14a2 2 0 0 1 2 2v3.5l4-2.5v8l-4-2.5"/><path d="M2 2l20 20"/></svg>
            </div>
            <div id="offTitle">摄像头已关闭</div>
            <div id="offText">为省电已停止采集</div>
            <button id="offBtn">打开摄像头</button>
          </div>
          <div id="toast"></div>
        </div>
        <footer>
          <div class="zoombar off" id="zoombar">
            <span class="zend" id="zmin">1×</span>
            <input type="range" id="zslider" min="1" max="5" step="0.1" value="1" aria-label="变焦">
            <span class="zend" id="zmax">5×</span>
            <span class="znow" id="zval">1.0×</span>
          </div>
          <div id="dock">
            <button class="ctl" id="flip">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M17 2l4 4-4 4"/><path d="M3 11V9a4 4 0 0 1 4-4h14"/><path d="M7 22l-4-4 4-4"/><path d="M21 13v2a4 4 0 0 1-4 4H3"/></svg>
              <span class="lbl">切换镜头</span><span class="val">当前 后置</span>
            </button>
            <button class="ctl" id="cam">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M15 10l5.5-3v10L15 14"/><rect x="2" y="6" width="13" height="12" rx="2.5"/></svg>
              <span class="lbl">摄像头</span><span class="val">开启中</span>
            </button>
            <button class="ctl" id="mic">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="9" y="2" width="6" height="11" rx="3"/><path d="M5 11a7 7 0 0 0 14 0"/><path d="M12 18v4"/></svg>
              <span class="lbl">麦克风</span><span class="val">已关闭</span>
            </button>
            <button class="ctl rec" id="rec">
              <svg class="ic-rec" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><circle cx="12" cy="12" r="6.5" fill="currentColor" stroke="none"/></svg>
              <svg class="ic-stop" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2"><rect x="7" y="7" width="10" height="10" rx="2.2" fill="currentColor" stroke="none"/></svg>
              <span class="lbl" id="recLbl">开始录像</span><span class="val" id="recVal">未录像</span>
            </button>
          </div>
          <div id="row">
            <a class="btn" id="snap" href="/snapshot.jpg" download="watchcam.jpg">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M3 8a2 2 0 0 1 2-2h2.5l1.2-1.8A1 1 0 0 1 9.5 4h5a1 1 0 0 1 .8.4L16.5 6H19a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><circle cx="12" cy="13" r="3.2"/></svg>
              截图
            </a>
            <button class="btn" id="fs">
              <svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><path d="M8 3H5a2 2 0 0 0-2 2v3"/><path d="M16 3h3a2 2 0 0 1 2 2v3"/><path d="M8 21H5a2 2 0 0 1-2-2v-3"/><path d="M16 21h3a2 2 0 0 0 2-2v-3"/></svg>
              全屏
            </button>
          </div>
        </footer>
        <div id="sheet">
          <div class="sheet-card">
            <div class="sheet-head"><b>录像文件</b><button class="sheet-close" id="sheetClose">完成</button></div>
            <div class="reclist" id="recList"></div>
          </div>
        </div>
        <script>
        (function () {
          var v = document.getElementById('v');
          var dot = document.getElementById('dot');
          var stateEl = document.getElementById('state');
          var hint = document.getElementById('hint');
          var off = document.getElementById('off');
          var offTitle = document.getElementById('offTitle');
          var offText = document.getElementById('offText');
          var offBtn = document.getElementById('offBtn');
          var clock = document.getElementById('clock');
          var flipBtn = document.getElementById('flip');
          var camBtn = document.getElementById('cam');
          var micBtn = document.getElementById('mic');
          var zSlider = document.getElementById('zslider');
          var zval = document.getElementById('zval');
          var zmaxEl = document.getElementById('zmax');
          var zoombar = document.getElementById('zoombar');
          var recBtn = document.getElementById('rec');
          var recLbl = document.getElementById('recLbl');
          var recVal = document.getElementById('recVal');
          var recBadge = document.getElementById('recBadge');
          var recTime = document.getElementById('recTime');
          var recsBtn = document.getElementById('recsBtn');
          var sheet = document.getElementById('sheet');
          var recList = document.getElementById('recList');
          var sheetClose = document.getElementById('sheetClose');
          var toast = document.getElementById('toast');
          var reBtn = document.getElementById('re');
          // 每个页面实例一个 cid：/stream、/audio 带上，/state 轮询刷新心跳；
          // 页面关闭时用 sendBeacon 通知 /leave，让手机立刻释放摄像头。
          var cid = Math.random().toString(36).slice(2) + Date.now().toString(36);
          function leave() {
            try {
              if (navigator.sendBeacon) { navigator.sendBeacon('/leave?cid=' + cid); }
            } catch (e) {}
          }
          window.addEventListener('pagehide', leave);
          window.addEventListener('beforeunload', leave);
          window.addEventListener('pageshow', function (e) {
            if (e.persisted) {
              cid = Math.random().toString(36).slice(2) + Date.now().toString(36);
              connect();
            }
          });
          var connected = false;
          var connectTimer = null;
          var toastTimer = null;
          var lastErr = '';
          var lastRecErr = '';
          var wantMic = false;
          var wasStopped = false;
          var recBusy = false;
          var lastRec = false;
          var st = { monitoring: true, cameraOn: false, micOn: false, front: false, zoom: 1, maxZoom: 5, viewers: 0, micError: '', recording: false, recSeconds: 0, recError: '' };

          function showToast(msg) {
            toast.textContent = msg;
            toast.className = 'show';
            clearTimeout(toastTimer);
            toastTimer = setTimeout(function () { toast.className = ''; }, 2800);
          }

          function setVal(btn, text) {
            var el = btn.querySelector('.val');
            if (el) { el.textContent = text; }
          }

          function fmtClock(sec) {
            sec = Math.max(0, Math.floor(sec || 0));
            var m = Math.floor(sec / 60);
            var s = sec % 60;
            return (m < 10 ? '0' : '') + m + ':' + (s < 10 ? '0' : '') + s;
          }

          // ---- 变焦滑动条：拖动时按 90ms 节流发送，松手补发最终值 ----
          var zoomActive = false;
          var zoomPending = null;
          var zoomTimer = null;
          var zoomLastSent = 0;

          function zoomFill(v) {
            var max = Number(zSlider.max) || 5;
            var pct = Math.max(0, Math.min(100, (v - 1) / Math.max(0.01, max - 1) * 100));
            zSlider.style.setProperty('--fill', pct.toFixed(1) + '%');
          }

          function flushZoom() {
            zoomTimer = null;
            if (zoomPending == null) { return; }
            var value = zoomPending;
            zoomPending = null;
            zoomLastSent = Date.now();
            control('action=zoom&value=' + value.toFixed(2));
          }

          function sendZoom(value) {
            zoomPending = value;
            if (zoomTimer) { return; }
            var wait = Math.max(0, 90 - (Date.now() - zoomLastSent));
            zoomTimer = setTimeout(flushZoom, wait);
          }

          function setZoomUI(v) {
            var max = Number(zSlider.max) || 5;
            var clamped = Math.max(1, Math.min(max, Number(v) || 1));
            zSlider.value = String(clamped);
            zval.textContent = clamped.toFixed(1) + '×';
            zoomFill(clamped);
          }

          zSlider.addEventListener('input', function () {
            zoomActive = true;
            var v = Number(zSlider.value);
            zval.textContent = v.toFixed(1) + '×';
            zoomFill(v);
            sendZoom(v);
          });
          function endZoom() {
            if (!zoomActive) { return; }
            zoomActive = false;
            sendZoom(Number(zSlider.value));
          }
          zSlider.addEventListener('change', endZoom);
          zSlider.addEventListener('pointerup', endZoom);
          zSlider.addEventListener('touchend', endZoom);
          zSlider.addEventListener('pointercancel', endZoom);

          // ---- 麦克风：16kHz 单声道 PCM，用 Web Audio 排程播放 ----
          var audioCtx = null;
          var audioAbort = null;
          var audioNext = 0;
          var audioStarting = false;

          function playSamples(samples) {
            if (!audioCtx) { return; }
            var buf = audioCtx.createBuffer(1, samples.length, 16000);
            if (buf.copyToChannel) { buf.copyToChannel(samples, 0); }
            else { buf.getChannelData(0).set(samples); }
            var src = audioCtx.createBufferSource();
            src.buffer = buf;
            src.connect(audioCtx.destination);
            var now = audioCtx.currentTime;
            if (audioNext < now + 0.04 || audioNext > now + 0.9) { audioNext = now + 0.1; }
            src.start(audioNext);
            audioNext += buf.duration;
          }

          function startAudio() {
            if (audioCtx || audioStarting) { return; }
            var AC = window.AudioContext || window.webkitAudioContext;
            if (!AC) { showToast('当前浏览器不支持音频播放'); return; }
            audioStarting = true;
            audioCtx = new AC();
            if (audioCtx.resume) { audioCtx.resume(); }
            audioNext = 0;
            audioAbort = new AbortController();
            fetch('/audio?cid=' + cid + '&t=' + Date.now(), { signal: audioAbort.signal, cache: 'no-store' }).then(function (res) {
              if (!res.ok || !res.body) { throw new Error('audio'); }
              var reader = res.body.getReader();
              var leftover = new Uint8Array(0);
              function pump() {
                return reader.read().then(function (r) {
                  if (r.done) { throw new Error('end'); }
                  var chunk = r.value;
                  var bytes = new Uint8Array(leftover.length + chunk.length);
                  bytes.set(leftover, 0);
                  bytes.set(chunk, leftover.length);
                  var usable = bytes.length - (bytes.length % 2);
                  leftover = bytes.slice(usable);
                  if (usable > 0) {
                    var view = new DataView(bytes.buffer, bytes.byteOffset, usable);
                    var n = usable / 2;
                    var samples = new Float32Array(n);
                    for (var i = 0; i < n; i++) { samples[i] = view.getInt16(i * 2, true) / 32768; }
                    playSamples(samples);
                  }
                  return pump();
                });
              }
              return pump();
            }).catch(function () {
              stopAudio();
            });
          }

          function stopAudio() {
            audioStarting = false;
            if (audioAbort) { try { audioAbort.abort(); } catch (e) {} audioAbort = null; }
            if (audioCtx) { try { audioCtx.close(); } catch (e) {} audioCtx = null; }
            audioNext = 0;
          }

          function applyState(s) {
            st = s;

            // 手机端已结束监控：保留网页，显示停止状态并断开画面；重新开始后自动恢复。
            if (s.monitoring === false) {
              wasStopped = true;
              connected = false;
              clearTimeout(connectTimer);
              dot.className = 'dot off';
              hint.style.display = 'none';
              stateEl.textContent = '监控已停止';
              if (v.getAttribute('src')) { v.removeAttribute('src'); }
              off.className = 'show';
              offTitle.textContent = '监控已停止';
              offText.textContent = '等待手机重新开始监控…';
              offBtn.style.display = 'none';
              stopAudio();
              recBadge.className = '';
              lastRec = false;
              recBtn.className = 'ctl rec';
              recLbl.textContent = '开始录像';
              recVal.textContent = '未录像';
              zSlider.disabled = true;
              zoombar.className = 'zoombar off';
              return;
            }
            if (wasStopped) {
              wasStopped = false;
              offBtn.style.display = '';
              offTitle.textContent = '摄像头已关闭';
              off.className = '';
              connect();
            }

            if (s.micError && s.micError !== lastErr) {
              lastErr = s.micError;
              wantMic = false;
              showToast(s.micError);
            }
            if (!s.micError) { lastErr = ''; }

            if (s.recError && s.recError !== lastRecErr) {
              lastRecErr = s.recError;
              showToast(s.recError);
            }
            if (!s.recError) { lastRecErr = ''; }

            var rec = !!s.recording;
            if (rec) {
              recBadge.className = 'show';
              recTime.textContent = fmtClock(s.recSeconds);
            } else {
              recBadge.className = '';
              if (lastRec) { showToast('录像已保存到手机 · 点右上角查看'); }
            }
            lastRec = rec;
            recBtn.className = 'ctl rec' + (rec ? ' on' : '');
            recLbl.textContent = rec ? '停止录像' : '开始录像';
            recVal.textContent = rec ? fmtClock(s.recSeconds) : (s.cameraOn ? '未录像' : '摄像头关闭');

            if (s.cameraOn) {
              off.className = '';
              dot.className = connected ? 'dot' : 'dot off';
              if (connected) {
                hint.style.display = 'none';
                stateEl.textContent = '实时画面 · ' + (s.front ? '前置' : '后置') + ' · ' + Number(s.zoom).toFixed(1) + '×' + (rec ? ' · 录像中' : '');
              }
            } else {
              off.className = 'show';
              offText.textContent = s.micOn ? '摄像头已关闭 · 麦克风监听中' : '为省电已停止采集';
              dot.className = 'dot off';
              hint.style.display = 'none';
              stateEl.textContent = connected ? (s.micOn ? '麦克风监听中 · 摄像头已关闭' : '摄像头已关闭 · 省电中') : '正在连接画面…';
            }

            setVal(flipBtn, s.front ? '当前 前置' : '当前 后置');
            setVal(camBtn, s.cameraOn ? '开启中' : '已关闭');
            camBtn.className = s.cameraOn ? 'ctl active' : 'ctl';
            if (s.micOn) { wantMic = false; }
            setVal(micBtn, s.micOn ? '监听中' : (wantMic ? '等待授权…' : '已关闭'));
            micBtn.className = s.micOn ? 'ctl active' : 'ctl';

            var maxZoom = Number(s.maxZoom) || 5;
            zSlider.max = String(maxZoom);
            zmaxEl.textContent = maxZoom.toFixed(0) + '×';
            zSlider.disabled = !s.cameraOn;
            zoombar.className = s.cameraOn ? 'zoombar' : 'zoombar off';
            if (!zoomActive && !zoomTimer && zoomPending == null && Date.now() - zoomLastSent > 350) {
              setZoomUI(s.zoom);
            }

            if (s.micOn) {
              if (!audioCtx) { startAudio(); }
            } else if (audioCtx || audioStarting) {
              stopAudio();
            }
          }

          function refresh() {
            fetch('/state?cid=' + cid + '&t=' + Date.now(), { cache: 'no-store' })
              .then(function (r) { return r.json(); })
              .then(applyState)
              .catch(function () {});
          }

          function control(q) {
            return fetch('/control?' + q + '&t=' + Date.now(), { cache: 'no-store' })
              .then(function (r) { return r.json(); })
              .then(function (j) {
                if (!j.ok && j.error) { wantMic = false; showToast(j.error); }
                refresh();
              })
              .catch(function () { wantMic = false; showToast('操作失败，请检查网络连接'); });
          }

          function connect() {
            if (st.monitoring === false) { return; }
            connected = false;
            dot.className = 'dot off';
            hint.style.display = 'block';
            hint.textContent = '正在开启手机摄像头…';
            clearTimeout(connectTimer);
            v.src = '/stream?cid=' + cid + '&t=' + Date.now();
            connectTimer = setTimeout(function () {
              connected = true;
              refresh();
            }, 1500);
            refresh();
          }

          v.onerror = function () {
            connected = false;
            dot.className = 'dot off';
            if (st.monitoring === false) { return; }
            stateEl.textContent = '连接中断，正在重试…';
            hint.style.display = 'block';
            hint.textContent = '连接中断，正在重试…';
            setTimeout(connect, 1500);
          };

          flipBtn.onclick = function () { control('action=flip'); };
          camBtn.onclick = function () { control('action=camera&on=' + (st.cameraOn ? '0' : '1')); };
          offBtn.onclick = function () { control('action=camera&on=1'); };
          recBtn.onclick = function () {
            if (recBusy) { return; }
            recBusy = true;
            var want = !st.recording;
            control('action=record&on=' + (want ? '1' : '0')).then(function () { recBusy = false; });
          };

          // ---- 录像文件列表（手机端录制，网页端下载） ----
          function escapeHtml(s) {
            return String(s).replace(/[&<>"']/g, function (c) {
              return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
            });
          }

          function fmtSize(n) {
            n = Number(n) || 0;
            if (n >= 1048576) { return (n / 1048576).toFixed(1) + ' MB'; }
            if (n >= 1024) { return Math.round(n / 1024) + ' KB'; }
            return n + ' B';
          }

          function fmtTime(epoch) {
            var d = new Date((Number(epoch) || 0) * 1000);
            function p(x) { return (x < 10 ? '0' : '') + x; }
            return p(d.getMonth() + 1) + '-' + p(d.getDate()) + ' ' + p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
          }

          function renderRecs(items) {
            if (!items || !items.length) {
              recList.innerHTML = '<div class="rec-empty">还没有录像<br>回到监控画面，点击底部「开始录像」</div>';
              return;
            }
            var html = '';
            for (var i = 0; i < items.length; i++) {
              var it = items[i];
              var name = String(it.name || '');
              var href = '/recording?name=' + encodeURIComponent(name);
              html += '<div class="rec-item">'
                + '<div class="rec-ic"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="14" rx="3"/><path d="M7 5v14"/><path d="M11 9.5l4.5 2.5-4.5 2.5z" fill="currentColor" stroke="none"/></svg></div>'
                + '<div class="rec-meta"><div class="rec-name">' + fmtTime(it.mtime) + '</div><div class="rec-sub">' + fmtSize(it.size) + ' · ' + escapeHtml(name) + '</div></div>'
                + '<a class="rec-dl" href="' + href + '" download="' + escapeHtml(name) + '">下载</a>'
                + '</div>';
            }
            recList.innerHTML = html;
          }

          function loadRecs() {
            recList.innerHTML = '<div class="rec-empty">正在读取…</div>';
            fetch('/recordings?t=' + Date.now(), { cache: 'no-store' })
              .then(function (r) { return r.json(); })
              .then(function (j) { renderRecs(j.items || []); })
              .catch(function () { recList.innerHTML = '<div class="rec-empty">读取失败，请检查连接</div>'; });
          }

          function openRecs() {
            sheet.className = 'show';
            loadRecs();
          }

          recsBtn.onclick = openRecs;
          sheetClose.onclick = function () { sheet.className = ''; };
          sheet.onclick = function (e) { if (e.target === sheet) { sheet.className = ''; } };
          micBtn.onclick = function () {
            if (st.micOn) {
              wantMic = false;
              control('action=mic&on=0');
            } else if (wantMic) {
              showToast('请在手机上允许麦克风权限');
            } else {
              wantMic = true;
              setVal(micBtn, '等待授权…');
              control('action=mic&on=1');
            }
          };
          reBtn.onclick = connect;
          document.getElementById('fs').onclick = function () {
            var el = document.documentElement;
            if (el.requestFullscreen) { el.requestFullscreen(); }
            else if (el.webkitRequestFullscreen) { el.webkitRequestFullscreen(); }
          };
          setInterval(function () {
            var d = new Date();
            clock.textContent = d.toTimeString().slice(0, 8);
          }, 1000);
          setInterval(refresh, 1000);
          connect();
        })();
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
        var dead: [NWConnection] = []
        for (_, conn) in clientsMap {
            if case .ready = conn.state {
                sendFrame(jpeg, to: conn)
            } else {
                dead.append(conn)
            }
        }
        for conn in dead {
            drop(conn)
        }
    }

    private func closeAudioClients() {
        let conns = Array(audioClients.values)
        audioClients.removeAll()
        for conn in conns {
            conn.cancel()
        }
    }

    private func drop(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        pending[id] = nil
        if let cid = connCID.removeValue(forKey: id) {
            cidConns[cid]?.remove(id)
            if cidConns[cid]?.isEmpty ?? true {
                cidConns.removeValue(forKey: cid)
            }
        }
        if audioClients.removeValue(forKey: id) != nil {
            conn.cancel()
            return
        }
        if clientsMap.removeValue(forKey: id) != nil {
            let count = clientsMap.count
            DispatchQueue.main.async {
                self.clients = count
            }
            if count == 0 {
                sessionQueue.async { [weak self] in
                    self?.setViewerPresent(false)
                }
            }
        }
        conn.cancel()
    }
}

// MARK: - 视频帧 / 音频帧处理

extension CameraServer: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            handleAudio(sampleBuffer)
        } else {
            handleVideo(sampleBuffer)
        }
    }

    private func handleVideo(_ sampleBuffer: CMSampleBuffer) {
        // 录像按采集帧率写入（不受网页推流 8fps 的节流影响）
        if recorder.isRecording {
            recorder.appendVideo(sampleBuffer)
        }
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

    /// iOS 上 `AVCaptureAudioDataOutput.audioSettings` 不可用，这里把采集到的原始音频
    /// 通过 `AVAudioConverter` 转成 16kHz / 单声道 / Int16 PCM 后推给网页端。
    private func handleAudio(_ sampleBuffer: CMSampleBuffer) {
        if recorder.isRecording {
            recorder.appendAudio(sampleBuffer)
        }
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc),
              let inFormat = AVAudioFormat(streamDescription: asbd) else { return }
        if audioConverter == nil || audioInFormat != inFormat {
            audioInFormat = inFormat
            audioConverter = AVAudioConverter(from: inFormat, to: audioOutFormat)
        }
        guard let converter = audioConverter else { return }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0, let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: frameCount) else { return }
        inBuf.frameLength = frameCount

        var abl = AudioBufferList()
        var blockBuffer: CMBlockBuffer?
        let copyStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: &abl,
            bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard copyStatus == noErr else { return }

        let srcList = UnsafeMutableAudioBufferListPointer(&abl)
        let dstList = UnsafeMutableAudioBufferListPointer(inBuf.mutableAudioBufferList)
        for i in 0..<min(srcList.count, dstList.count) {
            guard let srcData = srcList[i].mData, let dstData = dstList[i].mData else { continue }
            let size = min(Int(srcList[i].mDataByteSize), Int(dstList[i].mDataByteSize))
            if size > 0 {
                memcpy(dstData, srcData, size)
            }
        }

        let outCapacity = AVAudioFrameCount(Double(frameCount) * 16000.0 / max(inFormat.sampleRate, 1.0)) + 1024
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: audioOutFormat, frameCapacity: outCapacity) else { return }
        var supplied = false
        var convertError: NSError?
        let status = converter.convert(to: outBuf, error: &convertError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, outBuf.frameLength > 0, let channel = outBuf.int16ChannelData?[0] else { return }

        let byteCount = Int(outBuf.frameLength) * MemoryLayout<Int16>.size
        let data = Data(bytes: UnsafeRawPointer(channel), count: byteCount)
        netQueue.async { [weak self] in
            guard let self = self else { return }
            for (_, conn) in self.audioClients {
                conn.send(content: data, completion: .contentProcessed { [weak self] error in
                    if error != nil {
                        self?.drop(conn)
                    }
                })
            }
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
