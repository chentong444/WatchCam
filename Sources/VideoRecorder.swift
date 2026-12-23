import AVFoundation
import Foundation

/// 把采集到的视频 / 音频帧写成 MP4（H.264 + AAC），保存在 App 的 Documents/Recordings 目录。
/// 所有写文件操作都在私有串行队列上执行，采集线程只负责投递帧。
final class VideoRecorder {
    private let queue = DispatchQueue(label: "watchcam.recorder")
    private let lock = NSLock()
    private var recordingFlag = false
    private var generation = 0

    // 以下状态只在 queue 上访问
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var sessionStarted = false
    private var startPTS = CMTime.zero
    private var lastPTS = CMTime.zero
    private var fileURL: URL?
    private var pendingURL: URL?
    private var pendingIncludeAudio = false

    /// 写入失败时回调（主线程），参数为给用户看的提示
    var onError: ((String) -> Void)?

    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func makeFileName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "WatchCam-\(formatter.string(from: date)).mp4"
    }

    var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recordingFlag
    }

    /// 开始录制；文件在收到第一帧画面时才真正创建。返回预计的文件地址。
    @discardableResult
    func start(includeAudio: Bool) -> URL {
        let url = VideoRecorder.directory.appendingPathComponent(VideoRecorder.makeFileName())
        lock.lock()
        recordingFlag = true
        generation += 1
        lock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.discardWriter()
            self.pendingURL = url
            self.pendingIncludeAudio = includeAudio
            self.sessionStarted = false
            self.startPTS = .zero
            self.lastPTS = .zero
        }
        return url
    }

    /// 结束录制并完成文件写入；回调在主线程，返回最终文件地址与时长（没有有效画面时为 nil）。
    func stop(completion: @escaping (URL?, TimeInterval) -> Void) {
        lock.lock()
        guard recordingFlag else {
            lock.unlock()
            DispatchQueue.main.async { completion(nil, 0) }
            return
        }
        recordingFlag = false
        lock.unlock()
        queue.async { [weak self] in
            guard let self = self else { return }
            self.finish(completion: completion)
        }
    }

    /// 投递一帧视频（任意线程调用）。
    func appendVideo(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let gen = generation
        let active = recordingFlag
        lock.unlock()
        guard active else { return }
        queue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            if self.writer == nil {
                self.beginWriter(with: sampleBuffer)
            }
            guard let writer = self.writer, writer.status == .writing,
                  let input = self.videoInput, input.isReadyForMoreMediaData else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if !self.sessionStarted {
                writer.startSession(atSourceTime: pts)
                self.sessionStarted = true
                self.startPTS = pts
            }
            if input.append(sampleBuffer) {
                if CMTimeCompare(pts, self.lastPTS) > 0 {
                    self.lastPTS = pts
                }
            } else if writer.status == .failed {
                self.fail(writer.error?.localizedDescription ?? "写入失败")
            }
        }
    }

    /// 投递一帧音频（任意线程调用；麦克风开启时调用）。
    func appendAudio(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let gen = generation
        let active = recordingFlag
        lock.unlock()
        guard active else { return }
        queue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            guard let writer = self.writer, writer.status == .writing, self.sessionStarted,
                  let input = self.audioInput, input.isReadyForMoreMediaData else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard CMTimeCompare(pts, self.startPTS) >= 0 else { return }
            if input.append(sampleBuffer) {
                if CMTimeCompare(pts, self.lastPTS) > 0 {
                    self.lastPTS = pts
                }
            }
        }
    }

    // MARK: - 私有（全部在 queue 上执行）

    private func isCurrent(_ gen: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return gen == generation
    }

    private func beginWriter(with sampleBuffer: CMSampleBuffer) {
        guard let url = pendingURL else { return }
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let width = Int(dimensions.width)
        let height = Int(dimensions.height)
        guard width > 0, height > 0 else { return }

        try? FileManager.default.createDirectory(at: VideoRecorder.directory, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }

        do {
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let bitrate = width >= 1080 ? 6_000_000 : 3_000_000
            let compression: [String: Any] = [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoMaxKeyFrameIntervalKey: 30,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: compression
            ]
            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            guard w.canAdd(vInput) else {
                fail("无法创建视频轨道")
                return
            }
            w.add(vInput)

            var aInput: AVAssetWriterInput?
            if pendingIncludeAudio {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: 64_000
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                input.expectsMediaDataInRealTime = true
                if w.canAdd(input) {
                    w.add(input)
                    aInput = input
                }
            }

            guard w.startWriting() else {
                fail(w.error?.localizedDescription ?? "无法开始写入")
                return
            }
            writer = w
            videoInput = vInput
            audioInput = aInput
            fileURL = url
            pendingURL = nil
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func finish(completion: @escaping (URL?, TimeInterval) -> Void) {
        pendingURL = nil
        guard let writer = writer, sessionStarted, let url = fileURL else {
            discardWriter()
            DispatchQueue.main.async { completion(nil, 0) }
            return
        }
        let duration = max(0, CMTimeGetSeconds(CMTimeSubtract(lastPTS, startPTS)))
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        self.writer = nil
        self.videoInput = nil
        self.audioInput = nil
        self.fileURL = nil
        self.sessionStarted = false
        writer.finishWriting {
            let ok = writer.status == .completed
            if !ok {
                try? FileManager.default.removeItem(at: url)
            }
            DispatchQueue.main.async {
                completion(ok ? url : nil, ok ? duration : 0)
            }
        }
    }

    private func discardWriter() {
        if let w = writer {
            if w.status == .writing {
                w.cancelWriting()
            }
            writer = nil
        }
        videoInput = nil
        audioInput = nil
        sessionStarted = false
        if let url = fileURL ?? pendingURL {
            try? FileManager.default.removeItem(at: url)
        }
        fileURL = nil
        pendingURL = nil
    }

    private func fail(_ message: String) {
        discardWriter()
        lock.lock()
        recordingFlag = false
        lock.unlock()
        let text = "录像失败：\(message)"
        DispatchQueue.main.async { [weak self] in
            self?.onError?(text)
        }
    }
}
