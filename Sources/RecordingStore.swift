import AVFoundation
import Foundation

/// 一段已保存的录像文件。
struct RecordingItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let createdAt: Date
    let size: Int64
    var duration: TimeInterval

    var displayName: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM月dd日 HH:mm:ss"
        return formatter.string(from: createdAt)
    }

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }

    var durationText: String {
        guard duration > 0 else { return "--:--" }
        let total = max(0, Int(duration.rounded()))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// 读取 Documents/Recordings 下的录像文件列表。
enum RecordingStore {
    static var directory: URL { VideoRecorder.directory }

    static func list() -> [RecordingItem] {
        let fm = FileManager.default
        let dir = directory
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var items: [RecordingItem] = []
        for url in urls where url.pathExtension.lowercased() == "mp4" {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.creationDate ?? values?.contentModificationDate ?? Date.distantPast
            items.append(RecordingItem(id: url.lastPathComponent, url: url, createdAt: date, size: size, duration: 0))
        }
        return items.sorted { $0.createdAt > $1.createdAt }
    }
}
