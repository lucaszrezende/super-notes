import Foundation

/// Modo de diagnóstico por linha de comando. Existe para poder exercitar o
/// pipeline real (áudio → Whisper → LLM → Note) sem UI, tanto no CI quanto na
/// máquina do usuário quando ele reporta "o lembrete saiu com a data errada".
///
/// Uso:
///   SuperNotes --transcribe <arquivo.wav>
///   SuperNotes --extract "me lembra do dentista quinta às 3"
///   SuperNotes --pipeline <arquivo.wav>
///   SuperNotes --doctor
enum DebugCLI {

    /// Retorna true se algum modo de diagnóstico foi tratado (e o app deve sair).
    static func handleIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard let flagIndex = args.firstIndex(where: {
            ["--transcribe", "--extract", "--pipeline", "--doctor"].contains($0)
        }) else { return false }

        let flag = args[flagIndex]
        let value = flagIndex + 1 < args.count ? args[flagIndex + 1] : ""

        // Bloquear a main thread com semáforo daria deadlock: o trabalho roda no
        // MainActor e nunca seria escalonado. Em vez disso, bombeamos o run loop
        // até a Task terminar — é o que permite `await` de serviços @MainActor
        // antes de a UI existir.
        let finished = Locked(false)
        let code = Locked(Int32(0))

        Task { @MainActor in
            defer { finished.set(true) }
            do {
                switch flag {
                case "--doctor":   try await runDoctor()
                case "--transcribe":
                    guard !value.isEmpty else { throw CLIError.missingArgument("caminho do .wav") }
                    _ = try await transcribe(path: value, verbose: true)
                case "--extract":
                    guard !value.isEmpty else { throw CLIError.missingArgument("texto") }
                    try await extract(text: value, transcriptionSeconds: nil)
                case "--pipeline":
                    guard !value.isEmpty else { throw CLIError.missingArgument("caminho do .wav") }
                    let (text, seconds) = try await transcribe(path: value, verbose: false)
                    out("fala      \(text)")
                    try await extract(text: text, transcriptionSeconds: seconds)
                default: break
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                FileHandle.standardError.write(Data(("erro: " + message + "\n").utf8))
                code.set(1)
            }
        }

        // Timeout duro: um diagnóstico nunca pode ficar pendurado para sempre.
        let deadline = Date().addingTimeInterval(600)
        while !finished.get() {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
            if Date() > deadline {
                FileHandle.standardError.write(Data("erro: tempo esgotado\n".utf8))
                exit(2)
            }
        }
        exit(code.get())
    }

    // MARK: - Etapas

    @MainActor
    private static func transcribe(path: String, verbose: Bool) async throws -> (String, TimeInterval) {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CLIError.fileNotFound(url.path)
        }
        let env = AppEnvironmentProvider.shared
        let readiness = await env.transcription.readiness()
        guard readiness.isReady else {
            throw CLIError.notReady(readiness.blockingIssue ?? readiness.summary)
        }
        let started = Date()
        let result = try await env.transcription.transcribe(audioURL: url)
        let elapsed = Date().timeIntervalSince(started)
        if verbose {
            out("motor     \(result.engineID) · \(result.modelID)")
            out("idioma    \(result.language ?? "?")")
            out("tempo     \(String(format: "%.1f", elapsed))s")
            out("texto     \(result.text)")
        }
        return (result.text, elapsed)
    }

    @MainActor
    private static func extract(text: String, transcriptionSeconds: TimeInterval?) async throws {
        let env = AppEnvironmentProvider.shared
        await env.llm.refreshReadiness()
        out("llm       \(env.llm.readinessState.summary)")

        let started = Date()
        let note = await env.intentExtractor.extract(
            transcript: text, language: nil, source: .manual, now: Date()
        )
        let elapsed = Date().timeIntervalSince(started)

        out("")
        out("tipo      \(note.kind.rawValue)")
        out("título    \(note.title)")
        if let due = note.dueDate {
            let f = DateFormatter()
            f.dateFormat = "EEEE, d 'de' MMMM 'de' yyyy 'às' HH:mm"
            f.locale = Locale(identifier: "pt_BR")
            out("quando    \(f.string(from: due))\(note.isAllDay ? " (dia inteiro)" : "")")
        } else {
            out("quando    — (needsReview: \(note.needsReview), falta: \(note.missingFields.joined(separator: ", ")))")
        }
        if let end = note.endDate {
            out("fim       \(Fmt.full.string(from: end))")
        }
        if let rec = note.recurrence { out("repete    \(rec.rrule)") }
        if !note.alarmsMinutesBefore.isEmpty { out("alarmes   \(note.alarmsMinutesBefore.map { "\($0)min antes" }.joined(separator: ", "))") }
        if !note.checklist.isEmpty { out("itens     \(note.checklist.map(\.text).joined(separator: " · "))") }
        if !note.people.isEmpty { out("pessoas   \(note.people.joined(separator: ", "))") }
        if let loc = note.location { out("local     \(loc)") }
        if !note.tags.isEmpty { out("tags      \(note.tags.joined(separator: ", "))") }
        if note.priority != .normal { out("prioridade \(note.priority.rawValue)") }
        out("confiança \(String(format: "%.2f", note.confidence))")
        let total = (transcriptionSeconds ?? 0) + elapsed
        out("tempo     extração \(String(format: "%.1f", elapsed))s" +
            (transcriptionSeconds != nil ? " · total \(String(format: "%.1f", total))s" : ""))
    }

    @MainActor
    private static func runDoctor() async throws {
        let env = AppEnvironmentProvider.shared
        out("Super Notes \(AppInfo.displayVersion)")
        out("dados     \(Paths.support.path)")
        let t = await env.transcription.readiness()
        out("whisper   \(t.isReady ? "ok" : "indisponível") · \(t.summary)")
        if let issue = t.blockingIssue { out("          ↳ \(issue)") }
        out("binário   \(env.transcription.resolvedWhisperBinary() ?? "não encontrado")")
        let installed = env.whisperModels.installedModels()
        out("modelos   \(installed.isEmpty ? "nenhum baixado" : installed.map(\.id).joined(separator: ", "))")
        await env.llm.refreshReadiness()
        out("llm       \(env.llm.readinessState.isReady ? "ok" : "indisponível") · \(env.llm.readinessState.summary)")
        out("          modelos: \(env.llm.installedModels.isEmpty ? "nenhum" : env.llm.installedModels.joined(separator: ", "))")
        await env.noteStore.load()
        out("notas     \(env.noteStore.notes.count)")
    }

    // MARK: - Auxiliares

    private static func out(_ s: String) {
        FileHandle.standardOutput.write(Data((s + "\n").utf8))
    }

    private enum CLIError: LocalizedError {
        case missingArgument(String)
        case fileNotFound(String)
        case notReady(String)

        var errorDescription: String? {
            switch self {
            case .missingArgument(let what): return "faltou o argumento: \(what)"
            case .fileNotFound(let p): return "arquivo não encontrado: \(p)"
            case .notReady(let why): return "pipeline não está pronto — \(why)"
            }
        }
    }
}
