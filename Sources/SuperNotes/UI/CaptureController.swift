import Foundation
import SwiftUI
import AppKit
import Combine
import CoreGraphics
import ApplicationServices

/// Orquestrador de toda captura: voz, texto selecionado, reunião e resposta de
/// follow-up. É o único lugar que transiciona `CaptureState` — todo caminho de
/// erro termina em `.failure` e depois volta para `.idle`, para que a HUD nunca
/// fique presa num estado intermediário.
@MainActor
final class CaptureController: ObservableObject {

    // MARK: - Estado observável

    @Published private(set) var state: CaptureState = .idle
    @Published private(set) var liveTranscript: String = ""
    @Published private(set) var isMeetingMode: Bool = false
    @Published private(set) var meetingElapsed: TimeInterval = 0

    var onToast: ((Toast) -> Void)?

    // MARK: - Dependências

    private let settings: SettingsStore
    private let store: NoteStore
    private let index: SemanticIndex
    private let recorder: AudioRecorder
    private let archive: AudioArchive
    private let transcription: TranscriptionService
    private let extractor: IntentExtractor
    private let voiceCommands: VoiceCommandRouter
    private let summarizer: Summarizer
    private let notifications: NotificationScheduler
    private let sync: SyncCoordinator

    // MARK: - Estado interno

    /// Ação a repetir quando o usuário toca em "Tentar de novo".
    private enum RetryAction { case none, voice, selectedText, meeting, followUp }

    /// Task do pipeline em andamento (transcrição + LLM + gravação em disco).
    /// Guardada para que `cancel()` cancele de verdade, e não só troque a tela.
    private var pipeline: Task<Void, Never>?
    /// Encadeamento serial das transcrições dos blocos de reunião.
    private var chunkChain: Task<Void, Never>?
    private var idleResetTask: Task<Void, Never>?
    private var tickTimer: Timer?

    private var lastAction: RetryAction = .none
    private var followUpDraft: Note?
    /// True enquanto a gravação em curso é a resposta a uma pergunta do app.
    private var isRecordingFollowUp = false

    private var meetingSegments: [String] = []
    private var meetingChunkCount = 0
    private var meetingStart: Date?
    private var meetingLanguage: String?

    // MARK: - Init

    init(settings: SettingsStore, store: NoteStore, index: SemanticIndex,
         recorder: AudioRecorder, archive: AudioArchive, transcription: TranscriptionService,
         extractor: IntentExtractor, voiceCommands: VoiceCommandRouter, summarizer: Summarizer,
         notifications: NotificationScheduler, sync: SyncCoordinator) {
        self.settings = settings
        self.store = store
        self.index = index
        self.recorder = recorder
        self.archive = archive
        self.transcription = transcription
        self.extractor = extractor
        self.voiceCommands = voiceCommands
        self.summarizer = summarizer
        self.notifications = notifications
        self.sync = sync
    }

    // MARK: - Captura por voz

    func beginVoiceCapture() async {
        // Se o app está esperando a resposta de "para quando?", o mesmo atalho
        // grava a resposta em vez de começar uma captura nova.
        if case .awaitingFollowUp = state {
            await answerFollowUp()
            return
        }
        guard !isMeetingMode else {
            onToast?(.warning("Modo reunião ativo", "Pare a reunião antes de uma captura rápida."))
            return
        }
        if case .recording = state { return }
        if state.isBusy {
            onToast?(.warning("Aguarde", "A captura anterior ainda está sendo processada."))
            return
        }
        // Atalho pressionado com uma revisão aberta = o usuário quer começar de
        // novo; descartamos o rascunho explicitamente para não sumir em silêncio.
        if case .review = state { discardReview() }

        lastAction = .voice
        isRecordingFollowUp = false
        resetTransientWork()

        guard await ensureMicrophone() else { return }
        do {
            _ = try await recorder.start()
            liveTranscript = ""
            state = .recording(level: 0, elapsed: 0)
            startTicker()
        } catch {
            fail(error)
        }
    }

    func finishVoiceCapture() async {
        guard case .recording = state else { return }
        stopTicker()
        state = .transcribing(fraction: -1, message: "Preparando áudio…")
        let followUp = isRecordingFollowUp
        pipeline?.cancel()
        pipeline = Task { [weak self] in
            guard let self else { return }
            if followUp {
                await self.runFollowUpPipeline()
            } else {
                await self.runVoicePipeline()
            }
        }
    }

    func cancel() {
        idleResetTask?.cancel(); idleResetTask = nil
        pipeline?.cancel(); pipeline = nil
        chunkChain?.cancel(); chunkChain = nil
        stopTicker()
        recorder.cancel()

        if isMeetingMode {
            isMeetingMode = false
            meetingElapsed = 0
            meetingSegments = []
            meetingChunkCount = 0
            meetingStart = nil
            onToast?(.info("Reunião descartada"))
        }
        isRecordingFollowUp = false
        followUpDraft = nil
        liveTranscript = ""
        state = .idle
    }

    /// Repetição da última ação depois de um erro. Exposto para o botão
    /// "Tentar de novo" da HUD.
    func retry() async {
        let action = lastAction
        idleResetTask?.cancel(); idleResetTask = nil
        state = .idle
        switch action {
        case .voice: await beginVoiceCapture()
        case .selectedText: await captureSelectedText()
        case .meeting: await startMeeting()
        case .followUp:
            if let draft = followUpDraft {
                state = .awaitingFollowUp(question: L10n.t("capture.askWhen"), draft: draft)
            }
        case .none: break
        }
    }

    /// Fecha a HUD de erro sem repetir nada.
    func dismissFailure() {
        guard case .failure = state else { return }
        idleResetTask?.cancel(); idleResetTask = nil
        state = .idle
    }

    // MARK: - Pipeline de voz

    private func runVoicePipeline() async {
        var tempAudio: URL?
        do {
            let stopped = try await recorder.stop(minimumSeconds: settings.settings.minimumRecordingSeconds)
            tempAudio = stopped.url
            try Task.checkCancellation()

            let result = try await transcribeReportingProgress(stopped.url)
            try Task.checkCancellation()

            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw AppError.emptyTranscript }
            liveTranscript = text

            state = .thinking
            let command = await voiceCommands.classify(transcript: text)
            try Task.checkCancellation()

            // Comandos de voz não viram nota: executam a ação e some o áudio.
            if command.kind != .create && command.kind != .unknown {
                discardTemporaryAudio(stopped.url)
                tempAudio = nil
                await execute(command, transcript: text)
                return
            }

            let attachment = await archive.archive(tempURL: stopped.url, duration: stopped.duration)
            if attachment == nil { discardTemporaryAudio(stopped.url) }
            tempAudio = nil
            try Task.checkCancellation()

            var note = await extractor.extract(transcript: text, language: result.language, source: .voice)
            note.audio = attachment
            note.language = note.language ?? result.language
            // Confiança final combina transcrição e extração (a extração já
            // devolve a sua própria; multiplicar mantém a escala 0...1).
            note.confidence = min(1, max(0, note.confidence * max(0.1, result.confidence)))
            try Task.checkCancellation()

            await presentOrSave(note)
        } catch is CancellationError {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            softReset()
        } catch {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            fail(error)
        }
    }

    /// Transcreve alimentando `state` com o progresso publicado pelo serviço.
    private func transcribeReportingProgress(_ url: URL) async throws -> TranscriptionResult {
        let poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let p = self.transcription.progress
                let next = CaptureState.transcribing(
                    fraction: p.isActive ? p.fraction : -1,
                    message: p.message.isEmpty ? L10n.t("capture.transcribing") : p.message
                )
                if self.state != next, case .transcribing = self.state { self.state = next }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { poller.cancel() }
        return try await transcription.transcribe(audioURL: url)
    }

    // MARK: - Revisão / gravação

    private func presentOrSave(_ note: Note) async {
        var note = note
        if note.title.trimmingCharacters(in: .whitespaces).isEmpty {
            note.title = Self.fallbackTitle(from: note)
        }

        let s = settings.settings
        let missingDate = note.kind.expectsDate && note.dueDate == nil
        if missingDate && s.askFollowUpWhenMissing {
            followUpDraft = note
            lastAction = .followUp
            state = .awaitingFollowUp(question: L10n.t("capture.askWhen"), draft: note)
            return
        }
        if s.confirmBeforeSaving || note.needsReview {
            state = .review(note)
            return
        }
        await save(note)
    }

    func confirmReview(_ note: Note) async {
        followUpDraft = nil
        await save(note)
    }

    func discardReview() {
        pipeline?.cancel(); pipeline = nil
        idleResetTask?.cancel(); idleResetTask = nil
        followUpDraft = nil
        liveTranscript = ""
        state = .idle
        onToast?(.info("Captura descartada"))
    }

    func createManual(_ note: Note) async {
        lastAction = .none
        await save(note)
    }

    /// Persiste, indexa, agenda notificação e publica nos destinos. Falha de
    /// sincronização não impede a nota de existir localmente.
    private func save(_ note: Note) async {
        state = .saving
        var toStore = note
        toStore.updatedAt = Date()
        if toStore.title.trimmingCharacters(in: .whitespaces).isEmpty {
            toStore.title = Self.fallbackTitle(from: toStore)
        }
        let stored = store.add(toStore)
        await store.save()

        if let embedding = await index.index(stored) {
            var withEmbedding = store.note(id: stored.id) ?? stored
            withEmbedding.embedding = embedding
            store.update(withEmbedding)
            await store.save()
        }

        await notifications.schedule(for: stored)
        let targets = await sync.push(stored)

        let final = store.note(id: stored.id) ?? stored
        liveTranscript = ""
        state = .success(final, targets: targets)
        onToast?(Toast(kind: .success, title: final.title,
                       message: Self.savedSubtitle(for: final, targets: targets),
                       noteID: final.id))
        NotificationCenter.default.post(name: .superNotesNoteChanged, object: final.id)
        scheduleIdleReset(after: 2.0)
    }

    // MARK: - Follow-up ("para quando?")

    func answerFollowUp() async {
        guard case .awaitingFollowUp(_, let draft) = state else { return }
        followUpDraft = draft
        lastAction = .followUp
        guard await ensureMicrophone() else { return }
        do {
            _ = try await recorder.start()
            isRecordingFollowUp = true
            state = .recording(level: 0, elapsed: 0)
            startTicker()
        } catch {
            fail(error)
        }
    }

    /// "Preencher à mão": sai da pergunta por voz e cai direto na revisão.
    func editFollowUpDraft() {
        guard case .awaitingFollowUp(_, let draft) = state else { return }
        followUpDraft = nil
        isRecordingFollowUp = false
        state = .review(draft)
    }

    private func runFollowUpPipeline() async {
        isRecordingFollowUp = false
        guard var draft = followUpDraft else { softReset(); return }
        var tempAudio: URL?
        do {
            // Resposta curta: aceita gravações bem pequenas ("amanhã").
            let stopped = try await recorder.stop(minimumSeconds: 0.2)
            tempAudio = stopped.url
            try Task.checkCancellation()

            let result = try await transcribeReportingProgress(stopped.url)
            discardTemporaryAudio(stopped.url)   // o áudio da resposta não é arquivado
            tempAudio = nil
            try Task.checkCancellation()

            let answer = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else { throw AppError.emptyTranscript }

            state = .thinking
            // O extractor já combina LLM + DateParser; usamos o DateParser puro
            // como rede de segurança quando ele não achar data nenhuma.
            let parsed = await extractor.extract(transcript: answer, language: result.language, source: .followUp)
            try Task.checkCancellation()

            if let due = parsed.dueDate {
                draft.dueDate = due
                draft.isAllDay = parsed.isAllDay
                if let end = parsed.endDate { draft.endDate = end }
            } else if let resolved = dateParser().parse(answer) {
                draft.dueDate = resolved.date
                draft.isAllDay = resolved.isAllDay
            }

            if draft.rawTranscript.isEmpty { draft.rawTranscript = answer }
            else { draft.rawTranscript += "\n" + answer }

            if draft.dueDate != nil {
                draft.needsReview = false
                draft.missingFields.removeAll { $0 == "date" || $0 == "time" || $0 == "when" }
                followUpDraft = nil
                if settings.settings.confirmBeforeSaving {
                    state = .review(draft)
                } else {
                    await save(draft)
                }
            } else {
                // Não entendeu a data: cai para revisão manual em vez de
                // perguntar de novo em loop.
                followUpDraft = nil
                draft.needsReview = true
                onToast?(.warning("Não entendi a data", L10n.t("review.missingDate")))
                state = .review(draft)
            }
        } catch is CancellationError {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            softReset()
        } catch {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            // Erro na resposta não pode perder o rascunho: volta para revisão.
            Log.error(error, context: "follow-up", category: "capture")
            followUpDraft = nil
            onToast?(.warning("Não consegui ouvir a resposta", "Preencha a data abaixo."))
            state = .review(draft)
        }
    }

    // MARK: - Captura de texto selecionado

    func captureSelectedText() async {
        guard !isMeetingMode else {
            onToast?(.warning("Modo reunião ativo", "Pare a reunião antes de capturar texto."))
            return
        }
        if state.isBusy || hasPendingDraft {
            onToast?(.warning("Termine a captura atual", "Salve ou descarte antes de capturar texto."))
            return
        }
        lastAction = .selectedText
        resetTransientWork()

        let pasteboard = NSPasteboard.general
        let snapshot = Self.snapshotPasteboard(pasteboard)
        let previousText = Self.firstString(in: snapshot)
        let changeCountBefore = pasteboard.changeCount

        // ⌘C sintético exige Acessibilidade; sem ela usamos o que já está no
        // pasteboard, que é o caminho degradado real (o usuário copia à mão).
        let sentCopy = Self.sendCopyKeystroke()
        if sentCopy {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        let copied = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let didChange = pasteboard.changeCount != changeCountBefore

        var text = ""
        if didChange, let copied, !copied.isEmpty {
            text = copied
        } else if let previousText, !previousText.isEmpty {
            text = previousText
        }

        // Restaura sempre — o usuário não pode perder o que tinha copiado.
        if didChange { Self.restorePasteboard(snapshot, to: pasteboard) }

        guard !text.isEmpty else {
            fail(AppError.emptyTranscript, overrideMessage: "Nada selecionado para capturar",
                 recovery: sentCopy ? "Selecione um texto e tente de novo."
                                    : "Conceda Acessibilidade ao Super Notes ou copie o texto com ⌘C antes.")
            return
        }

        liveTranscript = text
        state = .thinking
        pipeline?.cancel()
        pipeline = Task { [weak self] in
            guard let self else { return }
            let note = await self.extractor.extract(transcript: text, language: nil, source: .selectedText)
            guard !Task.isCancelled else { self.softReset(); return }
            await self.presentOrSave(note)
        }
    }

    // MARK: - Modo reunião

    func startMeeting() async {
        guard !isMeetingMode else { return }
        if state.isBusy || hasPendingDraft {
            onToast?(.warning("Aguarde", "Uma captura ainda está em andamento."))
            return
        }
        lastAction = .meeting
        resetTransientWork()
        guard await ensureMicrophone() else { return }

        meetingSegments = []
        meetingChunkCount = 0
        meetingLanguage = nil
        meetingElapsed = 0
        liveTranscript = ""
        meetingStart = Date()

        let chunkSeconds = max(10, settings.settings.meetingChunkSeconds)
        do {
            _ = try await recorder.startChunked(chunkSeconds: chunkSeconds) { [weak self] url, idx in
                Task { @MainActor in self?.enqueueMeetingChunk(url: url, index: idx) }
            }
            isMeetingMode = true
            state = .recording(level: 0, elapsed: 0)
            startTicker()
            onToast?(.info("Modo reunião iniciado", "Transcrevendo a cada \(Int(chunkSeconds))s."))
        } catch {
            meetingStart = nil
            fail(error)
        }
    }

    func stopMeeting() async {
        guard isMeetingMode else { return }
        stopTicker()
        isMeetingMode = false
        state = .transcribing(fraction: -1, message: "Finalizando a reunião…")
        pipeline?.cancel()
        pipeline = Task { [weak self] in await self?.finishMeeting() }
    }

    /// Cada bloco entra numa fila serial para que a transcrição parcial apareça
    /// em ordem e nunca rode duas instâncias do whisper ao mesmo tempo.
    private func enqueueMeetingChunk(url: URL, index: Int) {
        meetingChunkCount += 1
        let previous = chunkChain
        chunkChain = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            do {
                let result = try await self.transcription.transcribe(audioURL: url)
                let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    self.meetingSegments.append(text)
                    self.liveTranscript = self.meetingSegments.joined(separator: " ")
                }
                if self.meetingLanguage == nil { self.meetingLanguage = result.language }
            } catch is CancellationError {
                // Reunião cancelada: nada a fazer além de limpar o arquivo.
            } catch {
                Log.error(error, context: "bloco de reunião #\(index)", category: "capture")
            }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func finishMeeting() async {
        var tempAudio: URL?
        do {
            let stopped = try await recorder.stop(minimumSeconds: 1.0)
            tempAudio = stopped.url
            try Task.checkCancellation()

            // Dá uma janela curta para o último bloco parcial chegar, e então
            // espera a fila de transcrição drenar.
            let countBefore = meetingChunkCount
            for _ in 0..<8 {
                if meetingChunkCount > countBefore { break }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            await chunkChain?.value
            try Task.checkCancellation()

            var transcript = meetingSegments.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            // Reunião mais curta que um bloco: nenhum chunk chegou, então
            // transcrevemos o arquivo inteiro.
            if transcript.isEmpty {
                let result = try await transcribeReportingProgress(stopped.url)
                transcript = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if meetingLanguage == nil { meetingLanguage = result.language }
            }
            guard !transcript.isEmpty else { throw AppError.emptyTranscript }
            liveTranscript = transcript
            try Task.checkCancellation()

            state = .thinking
            let summary = await summarizer.summarizeMeeting(transcript: transcript, language: meetingLanguage)
            try Task.checkCancellation()

            let attachment = await archive.archive(tempURL: stopped.url, duration: stopped.duration)
            if attachment == nil { discardTemporaryAudio(stopped.url) }
            tempAudio = nil

            let start = meetingStart ?? Date().addingTimeInterval(-stopped.duration)
            var note = Note()
            note.kind = .meeting
            note.title = summary.title.isEmpty
                ? "Reunião — \(Fmt.dayMonth.string(from: start))"
                : summary.title
            note.body = Self.meetingBody(summary)
            note.rawTranscript = transcript
            note.language = meetingLanguage
            note.dueDate = start
            note.endDate = start.addingTimeInterval(stopped.duration)
            note.isAllDay = false
            note.audio = attachment
            note.tags = ["reuniao"]
            note.people = summary.actionItems.compactMap(\.owner).uniqued()
            note.confidence = 0.9
            note.alarmsMinutesBefore = []

            state = .saving
            let stored = store.add(note)
            await store.save()
            if let embedding = await index.index(stored) {
                var withEmbedding = store.note(id: stored.id) ?? stored
                withEmbedding.embedding = embedding
                store.update(withEmbedding)
            }
            let targets = await sync.push(stored)

            // Cada ação vira uma tarefa própria, ligada pela tag #reuniao.
            let created = await createActionItems(summary.actionItems, meeting: stored)
            await store.save()

            meetingSegments = []
            meetingChunkCount = 0
            meetingStart = nil
            meetingElapsed = 0
            liveTranscript = ""

            let final = store.note(id: stored.id) ?? stored
            state = .success(final, targets: targets)
            onToast?(.success(final.title,
                              created > 0 ? "\(created) ação(ões) criada(s) com a tag #reuniao"
                                          : "Reunião salva"))
            NotificationCenter.default.post(name: .superNotesNoteChanged, object: final.id)
            scheduleIdleReset(after: 2.5)
        } catch is CancellationError {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            softReset()
        } catch {
            if let tempAudio { discardTemporaryAudio(tempAudio) }
            meetingSegments = []
            meetingChunkCount = 0
            meetingStart = nil
            meetingElapsed = 0
            fail(error)
        }
    }

    private func createActionItems(_ items: [Summarizer.ActionItem], meeting: Note) async -> Int {
        guard !items.isEmpty else { return 0 }
        let parser = dateParser()
        var count = 0
        for item in items {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            var task = Note()
            task.kind = .task
            task.title = Self.clampTitle(text)
            task.body = "Da reunião “\(meeting.title)”."
            task.rawTranscript = text
            task.language = meeting.language
            task.tags = ["reuniao"]
            if let owner = item.owner?.trimmingCharacters(in: .whitespacesAndNewlines), !owner.isEmpty {
                task.people = [owner]
            }
            if let phrase = item.whenPhrase, let resolved = parser.parse(phrase) {
                task.dueDate = resolved.date
                task.isAllDay = resolved.isAllDay
                task.alarmsMinutesBefore = settings.settings.defaultAlarmsMinutesBefore
            } else {
                task.needsReview = true
                task.missingFields = ["date"]
            }
            let stored = store.add(task)
            if let embedding = await index.index(stored) {
                var withEmbedding = store.note(id: stored.id) ?? stored
                withEmbedding.embedding = embedding
                store.update(withEmbedding)
            }
            if stored.dueDate != nil {
                await notifications.schedule(for: stored)
                await sync.push(stored)
            }
            count += 1
        }
        return count
    }

    // MARK: - Comandos de voz

    private func execute(_ command: VoiceCommand, transcript: String) async {
        switch command.kind {
        case .create, .unknown:
            break   // tratado no pipeline; nunca chega aqui
        case .queryAgenda:
            await runAgendaQuery(command)
        case .complete:
            await runComplete(command, transcript: transcript)
        case .snooze:
            await runSnooze(command, transcript: transcript)
        case .cancel:
            await runCancel(command, transcript: transcript)
        case .search:
            runSearch(command, transcript: transcript)
        }
    }

    private func runAgendaQuery(_ command: VoiceCommand) async {
        let parser = dateParser()
        let calendar = Calendar.current
        let anchor = parser.resolve(command.when)?.date ?? Date()
        let dayStart = calendar.startOfDay(for: anchor)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)

        let notes = store.scheduled(from: dayStart, to: dayEnd)
            .filter { $0.status == .open || $0.status == .snoozed }
        let events = await sync.upcoming(from: dayStart, to: dayEnd)

        var lines: [String] = []
        for note in notes.sorted(by: { ($0.dueDate ?? dayStart) < ($1.dueDate ?? dayStart) }) {
            let when = note.dueDate.map { note.isAllDay ? "dia todo" : Fmt.time.string(from: $0) } ?? "—"
            lines.append("• \(when) — \(note.title)")
        }
        for event in events.sorted(by: { $0.start < $1.start }) {
            let when = event.isAllDay ? "dia todo" : Fmt.time.string(from: event.start)
            lines.append("• \(when) — \(event.title)")
        }

        let headline = Fmt.weekdayLong.string(from: dayStart).capitalizedFirst
        let body = lines.isEmpty ? L10n.t("empty.agenda") : lines.joined(separator: "\n")

        // Nota efêmera só para a HUD mostrar o resumo; não vai para o store.
        var pseudo = Note()
        pseudo.kind = .note
        pseudo.title = lines.isEmpty ? "Nada em \(headline)" : "\(lines.count) item(ns) em \(headline)"
        pseudo.body = body
        pseudo.dueDate = dayStart
        pseudo.isAllDay = true

        state = .success(pseudo, targets: [])
        onToast?(Toast(kind: .info, title: pseudo.title, message: body))
        navigate(to: .agenda, query: nil)
        scheduleIdleReset(after: 4.0)
    }

    private func runComplete(_ command: VoiceCommand, transcript: String) async {
        let target = commandTarget(command, transcript: transcript)
        let pool = store.notes.filter { $0.status == .open || $0.status == .snoozed }
        guard let match = store.bestMatch(for: target, among: pool) else {
            notFound(target); return
        }
        store.setStatus(.done, for: match.id)
        notifications.cancel(for: match.id)
        await store.save()
        if let updated = store.note(id: match.id) {
            await sync.updateEverywhere(updated)
            finishCommand(with: updated, message: "Concluído")
        } else {
            finishCommand(with: match, message: "Concluído")
        }
    }

    private func runSnooze(_ command: VoiceCommand, transcript: String) async {
        let target = commandTarget(command, transcript: transcript)
        let pool = store.notes.filter { $0.status == .open || $0.status == .snoozed }
        guard let match = store.bestMatch(for: target, among: pool) else {
            notFound(target); return
        }
        let parser = dateParser()
        // Sem horário dito, adia uma hora — comportamento previsível.
        let until = parser.resolve(command.when)?.date
            ?? parser.parse(transcript)?.date
            ?? Date().addingTimeInterval(3600)

        store.snooze(id: match.id, until: until)
        await store.save()
        if let updated = store.note(id: match.id) {
            await notifications.schedule(for: updated)
            await sync.updateEverywhere(updated)
            finishCommand(with: updated, message: "Adiado para \(Fmt.relative(until))")
        } else {
            finishCommand(with: match, message: "Adiado para \(Fmt.relative(until))")
        }
    }

    private func runCancel(_ command: VoiceCommand, transcript: String) async {
        let target = commandTarget(command, transcript: transcript)
        let pool = store.notes.filter { $0.status != .cancelled }
        guard let match = store.bestMatch(for: target, among: pool) else {
            notFound(target); return
        }
        notifications.cancel(for: match.id)
        await sync.deleteEverywhere(match)
        store.setStatus(.cancelled, for: match.id)
        await store.save()
        let updated = store.note(id: match.id) ?? match
        finishCommand(with: updated, message: "Cancelado")
    }

    private func runSearch(_ command: VoiceCommand, transcript: String) {
        let term = commandTarget(command, transcript: transcript)
        guard !term.isEmpty else {
            fail(AppError.emptyTranscript, overrideMessage: "Não entendi o que procurar", recovery: nil)
            return
        }
        let hits = store.search(term)
        var pseudo = Note()
        pseudo.kind = .note
        pseudo.title = "\(hits.count) resultado(s) para “\(term)”"
        pseudo.body = hits.prefix(5).map { "• \($0.title)" }.joined(separator: "\n")
        state = .success(pseudo, targets: [])
        onToast?(.info(pseudo.title, hits.isEmpty ? nil : pseudo.body))
        navigate(to: .search, query: term)
        scheduleIdleReset(after: 3.0)
    }

    private func finishCommand(with note: Note, message: String) {
        state = .success(note, targets: note.externalRefs.map(\.provider))
        onToast?(.success(message, note.title))
        NotificationCenter.default.post(name: .superNotesNoteChanged, object: note.id)
        liveTranscript = ""
        scheduleIdleReset(after: 2.0)
    }

    private func notFound(_ target: String) {
        let label = target.isEmpty ? "isso" : "“\(target)”"
        let message = "Não encontrei nada para \(label)"
        Log.warn("comando de voz sem alvo: \(target)", category: "capture")
        state = .failure(message, recovery: "Diga o título como está na lista.")
        onToast?(.warning(message))
        scheduleIdleReset(after: 5.0)
    }

    /// Alvo do comando: o que a LLM extraiu ou, sem isso, o texto sem os
    /// gatilhos do comando.
    private func commandTarget(_ command: VoiceCommand, transcript: String) -> String {
        if let t = command.target?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return t }
        return Self.stripCommandTriggers(transcript)
    }

    // MARK: - Navegação (degradada quando a janela principal não está montada)

    private func navigate(to tab: MainTab, query: String?) {
        var info: [String: String] = ["tab": tab.rawValue]
        if let query, !query.isEmpty { info["query"] = query }
        CaptureOverlayWindow.shared.requestNavigation(tab: tab, query: query)
        NotificationCenter.default.post(name: .superNotesOpenMainWindow, object: nil, userInfo: info)
    }

    // MARK: - Infra

    /// Existe um rascunho esperando decisão do usuário (revisão ou follow-up).
    private var hasPendingDraft: Bool {
        switch state {
        case .review, .awaitingFollowUp: return true
        default: return false
        }
    }

    private func ensureMicrophone() async -> Bool {
        switch recorder.permissionState() {
        case .authorized:
            return true
        case .denied, .restricted:
            fail(AppError.microphoneDenied)
            return false
        case .notDetermined, .notConfigured:
            if await recorder.requestPermission() { return true }
            fail(AppError.microphoneDenied)
            return false
        }
    }

    private func dateParser() -> DateParser {
        let s = settings.settings
        return DateParser(now: Date(), calendar: .current,
                          defaultHour: s.defaultTimeOfDayHour,
                          defaultMinute: s.defaultTimeOfDayMinute)
    }

    private func discardTemporaryAudio(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { Log.error(error, context: "removendo áudio temporário", category: "capture") }
    }

    private func fail(_ error: Error, overrideMessage: String? = nil, recovery: String? = nil) {
        stopTicker()
        let appError = error as? AppError
        let message = overrideMessage ?? appError?.errorDescription ?? error.localizedDescription
        let suggestion = recovery ?? appError?.recoverySuggestion
        Log.error(error, context: "captura", category: "capture")
        liveTranscript = ""
        state = .failure(message, recovery: suggestion)
        onToast?(Toast(kind: .error, title: message, message: suggestion))
        scheduleIdleReset(after: 6.0)
    }

    /// Volta para `.idle` sem mensagem (cancelamento explícito do usuário).
    private func softReset() {
        stopTicker()
        liveTranscript = ""
        state = .idle
    }

    private func scheduleIdleReset(after seconds: Double) {
        idleResetTask?.cancel()
        idleResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            switch self.state {
            case .success, .failure: self.state = .idle
            default: break
            }
        }
    }

    private func resetTransientWork() {
        idleResetTask?.cancel(); idleResetTask = nil
        pipeline?.cancel(); pipeline = nil
        liveTranscript = ""
    }

    // MARK: - Ticker da HUD

    private func startTicker() {
        stopTicker()
        // 15 Hz é suficiente para a onda parecer contínua sem torrar CPU.
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)   // continua durante menus abertos
        tickTimer = timer
    }

    private func stopTicker() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func tick() {
        if isMeetingMode { meetingElapsed = recorder.elapsed }
        guard case .recording = state else { return }
        state = .recording(level: recorder.level, elapsed: recorder.elapsed)
    }

    // MARK: - Helpers estáticos

    private static func fallbackTitle(from note: Note) -> String {
        let source = note.body.isEmpty ? note.rawTranscript : note.body
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Sem título" : clampTitle(trimmed)
    }

    private static func clampTitle(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > 80 {
            let cut = text.prefix(80)
            if let lastSpace = cut.lastIndex(of: " ") {
                text = String(cut[cut.startIndex..<lastSpace])
            } else {
                text = String(cut)
            }
            text += "…"
        }
        while text.hasSuffix(".") { text.removeLast() }
        return text.capitalizedFirst
    }

    private static func savedSubtitle(for note: Note, targets: [ProviderID]) -> String? {
        var parts: [String] = []
        if let due = note.dueDate { parts.append(Fmt.relative(due)) }
        if !targets.isEmpty { parts.append(targets.map(\.displayName).joined(separator: ", ")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func meetingBody(_ summary: Summarizer.MeetingSummary) -> String {
        var out: [String] = []
        if !summary.summary.isEmpty { out.append(summary.summary) }
        if !summary.decisions.isEmpty {
            out.append("\nDecisões:\n" + summary.decisions.map { "• \($0)" }.joined(separator: "\n"))
        }
        if !summary.actionItems.isEmpty {
            let items = summary.actionItems.map { item -> String in
                var line = "• \(item.text)"
                if let owner = item.owner, !owner.isEmpty { line += " — \(owner)" }
                if let when = item.whenPhrase, !when.isEmpty { line += " (\(when))" }
                return line
            }
            out.append("\nAções:\n" + items.joined(separator: "\n"))
        }
        if !summary.topics.isEmpty {
            out.append("\nTópicos: " + summary.topics.joined(separator: ", "))
        }
        return out.joined(separator: "\n")
    }

    /// Remove os verbos-gatilho para sobrar só o alvo falado.
    private static func stripCommandTriggers(_ text: String) -> String {
        let triggers = [
            "marca como feito", "marcar como feito", "marca o", "marcar o", "marca a", "marcar a",
            "já fiz", "ja fiz", "concluí", "conclui", "concluir", "completa", "completar",
            "adia o", "adia a", "adiar o", "adiar a", "adia", "adiar", "empurra o", "empurra a", "empurra",
            "cancela o", "cancela a", "cancelar o", "cancelar a", "cancela", "cancelar",
            "apaga o", "apaga a", "apagar", "apaga", "remove o", "remove a", "remover", "remove",
            "procura por", "procurar por", "procura", "procurar", "busca por", "buscar por",
            "busca", "buscar", "encontra", "encontrar", "pesquisa", "pesquisar",
            "complete", "mark as done", "mark", "snooze", "postpone", "delete", "search for", "search", "find"
        ]
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = out.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
        for trigger in triggers where folded.hasPrefix(trigger) {
            out = String(out.dropFirst(trigger.count))
            break
        }
        // Sobras comuns de conectivos no começo.
        for filler in ["o ", "a ", "os ", "as ", "do ", "da ", "de ", "meu ", "minha ", "the ", "my "] {
            let f = out.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "pt_BR"))
            if f.hasPrefix(filler) { out = String(out.dropFirst(filler.count)) }
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?"))
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Pasteboard

    private struct PasteboardSnapshot {
        var items: [[NSPasteboard.PasteboardType: Data]] = []
    }

    private static func snapshotPasteboard(_ pb: NSPasteboard) -> PasteboardSnapshot {
        var snapshot = PasteboardSnapshot()
        for item in pb.pasteboardItems ?? [] {
            var payload: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if let data = item.data(forType: type) { payload[type] = data }
            }
            if !payload.isEmpty { snapshot.items.append(payload) }
        }
        return snapshot
    }

    private static func restorePasteboard(_ snapshot: PasteboardSnapshot, to pb: NSPasteboard) {
        pb.clearContents()
        guard !snapshot.items.isEmpty else { return }
        let items = snapshot.items.map { payload -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in payload { item.setData(data, forType: type) }
            return item
        }
        pb.writeObjects(items)
    }

    private static func firstString(in snapshot: PasteboardSnapshot) -> String? {
        for payload in snapshot.items {
            if let data = payload[.string], let text = String(data: data, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    /// Envia ⌘C ao app em primeiro plano. Devolve false quando não há permissão
    /// de Acessibilidade — nesse caso o chamador usa o pasteboard atual.
    private static func sendCopyKeystroke() -> Bool {
        guard AXIsProcessTrusted() else {
            Log.warn("sem Acessibilidade: usando o conteúdo atual do pasteboard", category: "capture")
            return false
        }
        guard let source = CGEventSource(stateID: .combinedSessionState) else { return false }
        let keyC: CGKeyCode = 0x08   // kVK_ANSI_C
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyC, keyDown: false) else { return false }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}

// MARK: - Pequenos utilitários locais

// fileprivate para não colidir com helpers homônimos de outros arquivos.
extension String {
    /// Só a primeira letra em maiúscula, preservando o resto (diferente de
    /// `capitalized`, que estraga siglas e nomes próprios).
    fileprivate var capitalizedFirst: String {
        guard let first = first else { return self }
        return String(first).uppercased() + dropFirst()
    }
}

extension Array where Element: Hashable {
    /// Remove duplicatas preservando a ordem de aparição.
    fileprivate func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
