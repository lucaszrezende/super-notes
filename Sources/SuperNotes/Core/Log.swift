import Foundation
import os

/// Logging unificado: vai para o unified logging do macOS (visível no Console.app)
/// e para um arquivo rotativo em ~/Library/Application Support/SuperNotes/logs/,
/// para que o usuário consiga anexar um log ao reportar bug.
enum Log {
    enum Level: String { case debug = "DEBUG", info = "INFO", warn = "WARN", error = "ERROR" }

    private static let subsystem = Paths.bundleID
    private static let queue = DispatchQueue(label: "com.supernotes.log", qos: .utility)
    private static let maxBytes: UInt64 = 4 * 1024 * 1024

    private static func logger(_ category: String) -> Logger { Logger(subsystem: subsystem, category: category) }

    static func debug(_ msg: @autoclosure () -> String, category: String = "app") {
        #if DEBUG
        emit(.debug, msg(), category)
        #endif
    }
    static func info(_ msg: @autoclosure () -> String, category: String = "app") { emit(.info, msg(), category) }
    static func warn(_ msg: @autoclosure () -> String, category: String = "app") { emit(.warn, msg(), category) }
    static func error(_ msg: @autoclosure () -> String, category: String = "app") { emit(.error, msg(), category) }
    static func error(_ err: Error, context: String = "", category: String = "app") {
        emit(.error, context.isEmpty ? "\(err)" : "\(context): \(err)", category)
    }

    private static func emit(_ level: Level, _ message: String, _ category: String) {
        let log = logger(category)
        switch level {
        case .debug: log.debug("\(message, privacy: .public)")
        case .info: log.info("\(message, privacy: .public)")
        case .warn: log.warning("\(message, privacy: .public)")
        case .error: log.error("\(message, privacy: .public)")
        }
        queue.async { appendToFile(level, message, category) }
    }

    static var logFile: URL { Paths.logs.appendingPathComponent("supernotes.log") }

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private static func appendToFile(_ level: Level, _ message: String, _ category: String) {
        let line = "[\(formatter.string(from: Date()))] [\(level.rawValue)] [\(category)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = logFile
        let fm = FileManager.default
        if let attrs = try? fm.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? UInt64, size > maxBytes {
            let rotated = Paths.logs.appendingPathComponent("supernotes.1.log")
            try? fm.removeItem(at: rotated)
            try? fm.moveItem(at: url, to: rotated)
        }
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: data)
        } else if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
