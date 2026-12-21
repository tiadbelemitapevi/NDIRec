import Foundation
import AppKit

/// Registro de eventos por dia em ~/Library/Logs/NDIRec/AAAA-MM-DD.log
/// (início/fim de gravação, arquivos, erros e alertas) — útil para conferir um evento depois.
enum EventLog {
    private static let queue = DispatchQueue(label: "ndirec.log", qos: .utility)

    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NDIRec", isDirectory: true)
    }

    static func write(_ message: String) {
        let now = Date()
        queue.async {
            let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
            let time = DateFormatter(); time.dateFormat = "HH:mm:ss"
            let dir = directory
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(day.string(from: now) + ".log")
            let line = "\(time.string(from: now))  \(message)\n"
            guard let data = line.data(using: .utf8) else { return }
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    static func openFolder() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }
}
