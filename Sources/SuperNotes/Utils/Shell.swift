import Foundation

/// Execução de processos externos (whisper-cli, ollama). Sempre com timeout,
/// captura de stdout/stderr e cancelamento — nunca deixa processo órfão.
enum Shell {
    struct Result: Sendable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
        var timedOut: Bool
        var isSuccess: Bool { exitCode == 0 && !timedOut }
    }

    enum ShellError: LocalizedError {
        case notFound(String)
        case failed(cmd: String, code: Int32, stderr: String)
        case timedOut(cmd: String, seconds: TimeInterval)

        var errorDescription: String? {
            switch self {
            case .notFound(let p): return "Executável não encontrado: \(p)"
            case .failed(let cmd, let code, let err):
                let tail = err.split(separator: "\n").suffix(6).joined(separator: "\n")
                return "\(cmd) falhou (código \(code)).\n\(tail)"
            case .timedOut(let cmd, let s): return "\(cmd) excedeu \(Int(s))s e foi cancelado."
            }
        }
    }

    /// Roda um executável e devolve o resultado. `onOutputLine` recebe linhas de
    /// stdout+stderr em tempo real (usado para barras de progresso).
    static func run(
        _ executable: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval = 600,
        onOutputLine: (@Sendable (String) -> Void)? = nil
    ) async throws -> Result {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw ShellError.notFound(executable)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var env = ProcessInfo.processInfo.environment
        environment?.forEach { env[$0.key] = $0.value }
        process.environment = env

        let outPipe = Pipe(), errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let collector = OutputCollector(onLine: onOutputLine)
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { collector.appendStdout(d) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if !d.isEmpty { collector.appendStderr(d) }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
                let finished = Locked(false)
                process.terminationHandler = { proc in
                    guard finished.exchange(true) == false else { return }
                    outPipe.fileHandleForReading.readabilityHandler = nil
                    errPipe.fileHandleForReading.readabilityHandler = nil
                    // Drena o que sobrou nos pipes.
                    if let d = try? outPipe.fileHandleForReading.readToEnd(), !d.isEmpty { collector.appendStdout(d) }
                    if let d = try? errPipe.fileHandleForReading.readToEnd(), !d.isEmpty { collector.appendStderr(d) }
                    cont.resume(returning: Result(
                        exitCode: proc.terminationStatus,
                        stdout: collector.stdoutText,
                        stderr: collector.stderrText,
                        timedOut: false
                    ))
                }

                do {
                    try process.run()
                } catch {
                    if finished.exchange(true) == false { cont.resume(throwing: error) }
                    return
                }

                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    process.terminate()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    }
                    if finished.exchange(true) == false {
                        outPipe.fileHandleForReading.readabilityHandler = nil
                        errPipe.fileHandleForReading.readabilityHandler = nil
                        cont.resume(throwing: ShellError.timedOut(cmd: executable, seconds: timeout))
                    }
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    /// Procura um executável no PATH e nos diretórios usuais do Homebrew.
    static func which(_ name: String, extraPaths: [String] = []) -> String? {
        let candidates = extraPaths + [
            "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin",
            "\(NSHomeDirectory())/.local/bin", "\(NSHomeDirectory())/bin"
        ]
        for dir in candidates {
            let p = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let p = (String(dir) as NSString).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: p) { return p }
            }
        }
        return nil
    }
}

/// Buffer thread-safe para stdout/stderr de um processo.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()
    private var pending = ""
    private let onLine: (@Sendable (String) -> Void)?

    init(onLine: (@Sendable (String) -> Void)?) { self.onLine = onLine }

    func appendStdout(_ d: Data) { lock.lock(); out.append(d); lock.unlock(); emit(d) }
    func appendStderr(_ d: Data) { lock.lock(); err.append(d); lock.unlock(); emit(d) }

    private func emit(_ d: Data) {
        guard let onLine, let s = String(data: d, encoding: .utf8) else { return }
        lock.lock()
        pending += s
        var lines: [String] = []
        while let idx = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
            lines.append(String(pending[pending.startIndex..<idx]))
            pending = String(pending[pending.index(after: idx)...])
        }
        lock.unlock()
        for l in lines where !l.isEmpty { onLine(l) }
    }

    var stdoutText: String { lock.lock(); defer { lock.unlock() }; return String(data: out, encoding: .utf8) ?? "" }
    var stderrText: String { lock.lock(); defer { lock.unlock() }; return String(data: err, encoding: .utf8) ?? "" }
}

/// Wrapper mínimo para estado mutável compartilhado entre closures.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func exchange(_ newValue: T) -> T {
        lock.lock(); defer { lock.unlock() }
        let old = value; value = newValue; return old
    }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}
