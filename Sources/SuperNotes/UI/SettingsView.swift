import SwiftUI
import AppKit

// Tela de Ajustes: TabView com as 7 abas de `SettingsTab`.
// Cada aba recebe os serviços de que precisa como @ObservedObject para
// receber os @Published (progresso de download, estados de autorização…).
//
// Sistema visual: toda seção vive num SectionCard; controles à direita via
// SettingRow; estados sempre como Badge; animações só via Theme.Motion.

@MainActor
struct SettingsView: View {
    @EnvironmentObject private var env: AppEnvironment

    var body: some View {
        TabView(selection: $env.selectedSettingsTab) {
            TranscriptionSettingsTab(store: env.settingsStore, models: env.whisperModels, transcription: env.transcription)
                .tabItem { Label(SettingsTab.transcription.title, systemImage: SettingsTab.transcription.symbolName) }
                .tag(SettingsTab.transcription)

            IntelligenceSettingsTab(store: env.settingsStore, llm: env.llm)
                .tabItem { Label(SettingsTab.intelligence.title, systemImage: SettingsTab.intelligence.symbolName) }
                .tag(SettingsTab.intelligence)

            IntegrationsSettingsTab(store: env.settingsStore, sync: env.sync)
                .tabItem { Label(SettingsTab.integrations.title, systemImage: SettingsTab.integrations.symbolName) }
                .tag(SettingsTab.integrations)

            ShortcutsSettingsTab(store: env.settingsStore, hotkeys: env.hotkeys)
                .tabItem { Label(SettingsTab.shortcuts.title, systemImage: SettingsTab.shortcuts.symbolName) }
                .tag(SettingsTab.shortcuts)

            NotificationsSettingsTab(store: env.settingsStore, notifications: env.notifications, digest: env.digest)
                .tabItem { Label(SettingsTab.notifications.title, systemImage: SettingsTab.notifications.symbolName) }
                .tag(SettingsTab.notifications)

            PrivacySettingsTab(store: env.settingsStore)
                .tabItem { Label(SettingsTab.privacy.title, systemImage: SettingsTab.privacy.symbolName) }
                .tag(SettingsTab.privacy)

            AboutSettingsTab(store: env.settingsStore, updater: env.updateChecker)
                .tabItem { Label(SettingsTab.about.title, systemImage: SettingsTab.about.symbolName) }
                .tag(SettingsTab.about)
        }
        .frame(minWidth: 720, idealWidth: 820, maxWidth: .infinity,
               minHeight: 520, idealHeight: 660, maxHeight: .infinity)
    }
}

// MARK: - Utilidades locais

/// Envelope de rolagem comum a todas as abas. Limita a largura da coluna
/// para o texto não esticar demais em janelas largas.
private struct SettingsScroll<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.spacingL) {
                content
            }
            .padding(Theme.spacingL)
            .frame(maxWidth: 880, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

/// Cores de superfície locais (espelham as usadas pelos componentes).
private enum Surf {
    static var card: Color { Color(nsColor: .controlBackgroundColor) }
    static var stroke: Color { Color(nsColor: .separatorColor) }
    static var subtle: Color { Color(nsColor: .windowBackgroundColor) }
}

@MainActor
private func openExternal(_ string: String) {
    guard let url = URL(string: string) else {
        Log.warn("URL inválida ignorada: \(string)", category: "settings")
        return
    }
    NSWorkspace.shared.open(url)
}

private func authBadge(for state: TargetAuthState) -> Badge {
    switch state {
    case .authorized: return Badge(state.displayName, systemImage: "checkmark.circle.fill", color: .green)
    case .denied: return Badge(state.displayName, systemImage: "xmark.circle.fill", color: .red)
    case .restricted: return Badge(state.displayName, systemImage: "lock.fill", color: .red)
    case .notDetermined: return Badge(state.displayName, systemImage: "questionmark.circle.fill", color: .orange)
    case .notConfigured: return Badge(state.displayName, systemImage: "slash.circle", color: .gray)
    }
}

/// Ollama devolve tags com `:latest` implícito — normaliza a comparação.
private func hasInstalledModel(_ id: String, in installed: [String]) -> Bool {
    if installed.contains(id) { return true }
    let withLatest = id.contains(":") ? id : id + ":latest"
    if installed.contains(withLatest) { return true }
    return installed.contains { $0.hasPrefix(id + ":") }
}

private func minutesLabel(_ m: Int) -> String {
    switch m {
    case 0: return "Na hora"
    case 1440: return "1 dia antes"
    case 60: return "1 hora antes"
    case let v where v % 60 == 0 && v > 60: return "\(v / 60) horas antes"
    default: return "\(m) min antes"
    }
}

/// Nome em português do tipo de captura (local — `CaptureKind` é do contrato).
private func kindDisplayName(_ kind: CaptureKind) -> String {
    switch kind {
    case .reminder: return "Lembrete"
    case .task: return "Tarefa"
    case .event: return "Compromisso"
    case .note: return "Nota"
    case .idea: return "Ideia"
    case .list: return "Lista"
    case .meeting: return "Reunião"
    }
}

/// Linha padrão de status: badge + resumo à esquerda, ação à direita.
/// Usada pelos blocos de prontidão (Whisper, LLM, Acessibilidade).
@MainActor
private struct StatusSummaryRow<Trailing: View>: View {
    let state: TargetAuthState
    let summary: String
    let issue: String?
    private let trailing: Trailing

    init(state: TargetAuthState, summary: String, issue: String? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.state = state
        self.summary = summary
        self.issue = issue
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            VStack(alignment: .leading, spacing: 4) {
                authBadge(for: state)
                Text(summary)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let issue, !issue.isEmpty {
                    Label(issue, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: Theme.spacingS)
            trailing
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: state)
    }
}

/// Barra de download fina (4 pt) com porcentagem em dígito tabular e botão
/// de cancelar que só aparece quando o mouse está sobre a linha.
@MainActor
private struct ThinDownloadBar: View {
    let progress: ProgressState
    var title: String?
    var onCancel: (() -> Void)?

    @State private var hovering = false

    private var isIndeterminate: Bool { progress.fraction < 0 }
    private var clamped: Double { min(max(progress.fraction, 0), 1) }
    private var label: String {
        if let title, !title.isEmpty { return title }
        return progress.message.isEmpty ? "Baixando…" : progress.message
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: Theme.spacingS) {
                Text(label)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Theme.spacingS)
                if !isIndeterminate {
                    Text("\(Int((clamped * 100).rounded()))%")
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if let onCancel {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    .help("Cancelar download")
                    .accessibilityLabel("Cancelar download")
                }
            }

            if isIndeterminate {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                // Trilha custom: mais fina e discreta que a ProgressView padrão.
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                        Capsule(style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: max(4, geo.size.width * CGFloat(clamped)))
                    }
                }
                .frame(height: 4)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: clamped)
            }
        }
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(isIndeterminate ? "Em andamento" : "\(Int((clamped * 100).rounded())) por cento")
    }
}

/// Moldura comum aos cartões de modelo (Whisper e LLM): o ativo ganha fundo
/// accent a 8%, o recomendado uma borda accent sutil de 1,5 pt, e todos
/// respondem ao hover — a mesma gramática visual nas duas abas.
private struct ModelCardChrome: ViewModifier {
    let isActive: Bool
    let isRecommended: Bool
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(Theme.spacingM)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                    .fill(fill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                    .strokeBorder(stroke, lineWidth: (isActive || isRecommended) ? 1.5 : 1)
            )
            .onHover { inside in
                withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
            }
    }

    private var fill: Color {
        if isActive { return Color.accentColor.opacity(0.08) }
        if hovering { return Color.primary.opacity(0.04) }
        return Surf.subtle
    }

    private var stroke: Color {
        if isActive { return Color.accentColor }
        if isRecommended { return Color.accentColor.opacity(hovering ? 0.6 : 0.4) }
        return hovering ? Color.primary.opacity(0.18) : Surf.stroke
    }
}

private extension View {
    func modelCardChrome(isActive: Bool, isRecommended: Bool) -> some View {
        modifier(ModelCardChrome(isActive: isActive, isRecommended: isRecommended))
    }
}

/// Botão destrutivo em dois passos, sem NSAlert: o primeiro clique arma a
/// confirmação (que se desarma sozinha em 4 s), o segundo executa.
@MainActor
private struct ConfirmDestructiveButton: View {
    let title: String
    let confirmTitle: String
    var discreet: Bool = false
    var accessibilityName: String?
    let action: () -> Void

    @State private var confirming = false
    @State private var revertTask: Task<Void, Never>?

    var body: some View {
        HStack(spacing: Theme.spacingS) {
            if confirming {
                Button(confirmTitle, role: .destructive) {
                    revertTask?.cancel()
                    confirming = false
                    action()
                }
                .standardTransition()
                Button("Cancelar") { disarm() }
                    .buttonStyle(.link)
                    .font(Theme.captionFont)
            } else {
                // Discreto: só texto vermelho, sem moldura chamando atenção.
                Group {
                    if discreet {
                        Button(title, role: .destructive) { arm() }
                            .buttonStyle(.borderless)
                    } else {
                        Button(title, role: .destructive) { arm() }
                    }
                }
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: confirming)
        .accessibilityLabel(accessibilityName ?? title)
        .onDisappear { revertTask?.cancel() }
    }

    private func arm() {
        confirming = true
        revertTask?.cancel()
        revertTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { confirming = false }
        }
    }

    private func disarm() {
        revertTask?.cancel()
        confirming = false
    }
}

// MARK: - Aba 1 · Transcrição

@MainActor
private struct TranscriptionSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var models: WhisperModelManager
    @ObservedObject var transcription: TranscriptionService

    @State private var readiness: EngineReadiness?
    @State private var isCheckingReadiness = false

    private let languages: [(code: String, name: String)] = [
        ("auto", "Detectar automaticamente"),
        ("pt", "Português"),
        ("en", "Inglês"),
        ("es", "Espanhol"),
        ("fr", "Francês"),
        ("de", "Alemão"),
        ("it", "Italiano")
    ]

    var body: some View {
        SettingsScroll {
            SectionCard("Motor de transcrição", systemImage: "waveform") {
                SettingRow("Motor", description: "Whisper roda 100% local e entende português muito melhor. O motor da Apple não precisa de download.") {
                    Picker("", selection: $store.settings.transcriptionEngine) {
                        ForEach(TranscriptionEngineID.allCases, id: \.self) { engine in
                            Text(engine.displayName).tag(engine)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 260)
                    .accessibilityLabel("Motor de transcrição")
                }

                Divider()

                if let readiness {
                    StatusSummaryRow(
                        state: readiness.isReady ? .authorized : .notConfigured,
                        summary: readiness.summary,
                        issue: readiness.blockingIssue
                    ) {
                        AsyncButton("Verificar", systemImage: "arrow.clockwise") { await refreshReadiness() }
                    }
                } else {
                    HStack(alignment: .top, spacing: Theme.spacingM) {
                        Text(isCheckingReadiness ? "Verificando…" : "Estado ainda não verificado.")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: Theme.spacingS)
                        AsyncButton("Verificar", systemImage: "arrow.clockwise") { await refreshReadiness() }
                    }
                }
            }

            if store.settings.transcriptionEngine == .whisperCpp {
                SectionCard("Modelos Whisper",
                            subtitle: "Baixados uma única vez para \(Paths.whisperModels.path). Quanto maior, melhor o português — e mais lento.",
                            systemImage: "arrow.down.circle") {
                    ForEach(WhisperModelManager.catalog, id: \.id) { info in
                        WhisperModelCard(
                            info: info,
                            isActive: store.settings.whisperModelID == info.id,
                            isDownloaded: models.isDownloaded(info.id),
                            progress: models.downloads[info.id],
                            onUse: { store.settings.whisperModelID = info.id },
                            onDownload: { await download(info) },
                            onCancel: { models.cancelDownload(info.id) },
                            onDelete: { models.delete(info.id) }
                        )
                    }

                    Divider()

                    HStack {
                        Text("Espaço usado pelos modelos")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(Fmt.bytes(models.totalBytesOnDisk()))
                            .font(Theme.captionFont)
                            .monospacedDigit()
                    }
                }
                .standardTransition()
            } else {
                SectionCard("Reconhecimento da Apple", systemImage: "apple.logo") {
                    Text("O motor da Apple não usa modelos baixados. Ele exige permissão de Reconhecimento de Fala e a qualidade em português é boa para frases curtas, mas cai em áudios longos ou com ruído.")
                        .font(Theme.bodyFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .standardTransition()
            }

            SectionCard("Qualidade e desempenho", systemImage: "slider.horizontal.3") {
                SettingRow("Idioma falado", description: "Fixar o idioma acelera e evita trocas erradas no meio da frase.") {
                    Picker("", selection: $store.settings.spokenLanguage) {
                        ForEach(languages, id: \.code) { lang in
                            Text(lang.name).tag(lang.code)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 220)
                    .accessibilityLabel("Idioma falado")
                }

                Divider()

                SettingRow("Threads", description: "Mais threads = mais rápido, até o número de núcleos de desempenho do seu Mac.") {
                    Stepper(value: $store.settings.whisperThreads, in: 1...16) {
                        Text("\(store.settings.whisperThreads)")
                            .monospacedDigit()
                            .frame(minWidth: 24, alignment: .trailing)
                    }
                    .accessibilityLabel("Número de threads")
                }

                Divider()

                SettingRow("Usar GPU (Metal)", description: "Desligue apenas se notar instabilidade. Com GPU é várias vezes mais rápido.") {
                    Toggle("", isOn: $store.settings.whisperUseGPU)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Usar GPU")
                }

                Divider()

                SettingRow("Beam size", description: "Valores maiores melhoram um pouco a precisão e custam tempo. 5 é o equilíbrio.") {
                    Stepper(value: $store.settings.whisperBeamSize, in: 1...8) {
                        Text("\(store.settings.whisperBeamSize)")
                            .monospacedDigit()
                            .frame(minWidth: 24, alignment: .trailing)
                    }
                    .accessibilityLabel("Beam size")
                }

                Divider()

                SettingRow("Prompt inicial",
                           description: "Nomes próprios e jargão que você usa muito. Ex.: “Marina, Dr. Ferraz, Projeto Aurora, Nubank”.",
                           vertical: true) {
                    TextField("Opcional", text: $store.settings.whisperInitialPrompt, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Prompt inicial do Whisper")
                }
            }

            SectionCard("Binário do whisper-cli", systemImage: "terminal") {
                FolderPickerRow(
                    "Caminho do executável",
                    description: "Deixe vazio para descoberta automática (Homebrew, /usr/local/bin, PATH).",
                    path: $store.settings.whisperBinaryPath,
                    placeholder: "Descoberta automática",
                    allowsFiles: true,
                    buttonTitle: "Procurar…"
                )

                Divider()

                HStack(alignment: .firstTextBaseline, spacing: Theme.spacingS) {
                    Text("Em uso agora:")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                    if let resolved = transcription.resolvedWhisperBinary() {
                        CopyableText(resolved, monospaced: true, lineLimit: 1, accessibilityName: "caminho do whisper-cli")
                    } else {
                        Text("não encontrado — instale com “brew install whisper-cpp”")
                            .font(Theme.captionFont)
                            .foregroundStyle(.orange)
                    }
                }

                if transcription.progress.isActive {
                    Divider()
                    ProgressBarRow(transcription.progress, title: "Transcrevendo")
                        .standardTransition()
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: transcription.progress.isActive)
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.transcriptionEngine)
        .task { @MainActor in await refreshReadiness() }
    }

    private func refreshReadiness() async {
        isCheckingReadiness = true
        readiness = await transcription.readiness()
        isCheckingReadiness = false
    }

    private func download(_ info: WhisperModelInfo) async {
        do {
            _ = try await models.download(info.id)
            // Depois de baixar, adota o modelo se nenhum outro estiver presente.
            if !models.isDownloaded(store.settings.whisperModelID) {
                store.settings.whisperModelID = info.id
            }
            await refreshReadiness()
        } catch is CancellationError {
            Log.info("download do modelo \(info.id) cancelado", category: "settings")
        } catch {
            Log.error(error, context: "baixando modelo \(info.id)", category: "settings")
            env.show(error: error)
        }
    }
}

/// Cartão de um modelo Whisper: nome forte, tamanho e trade-off em caption,
/// estado como Badge, download com barra fina e Apagar discreto.
@MainActor
private struct WhisperModelCard: View {
    let info: WhisperModelInfo
    let isActive: Bool
    let isDownloaded: Bool
    let progress: ProgressState?
    let onUse: () -> Void
    let onDownload: () async -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void

    private var isDownloading: Bool { progress?.isActive == true }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.spacingS) {
                Text(info.displayName)
                    .font(Theme.bodyFont.weight(.semibold))
                Text(Fmt.bytes(info.approxBytes))
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if info.recommended {
                    Badge("Recomendado", systemImage: "star.fill", color: .accentColor)
                }
                Spacer(minLength: Theme.spacingS)
                if isDownloaded {
                    Badge("Baixado", systemImage: "checkmark.circle.fill", color: .green)
                } else if !isDownloading {
                    // Continua visível mesmo quando ativo: avisa que o modelo
                    // escolhido ainda não está no disco.
                    Badge("Não baixado", systemImage: "arrow.down.circle", color: .gray)
                }
                if isActive {
                    Badge("Em uso", systemImage: "checkmark", color: .accentColor, filled: true)
                }
            }

            Text(info.notes)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let progress, progress.isActive {
                ThinDownloadBar(progress: progress,
                                title: progress.message.isEmpty ? "Baixando \(info.displayName)…" : nil,
                                onCancel: onCancel)
                    .standardTransition()
            }

            if !isDownloading {
                HStack(spacing: Theme.spacingS) {
                    if isDownloaded {
                        if !isActive {
                            Button("Usar este", action: onUse)
                                .buttonStyle(.borderedProminent)
                        }
                        ConfirmDestructiveButton(
                            title: L10n.t("action.delete"),
                            confirmTitle: "Confirmar exclusão",
                            discreet: true,
                            accessibilityName: "Apagar modelo \(info.displayName)",
                            action: onDelete
                        )
                    } else {
                        AsyncButton(L10n.t("action.download"), systemImage: "arrow.down.circle", action: onDownload)
                            .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                }
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: isDownloading)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: isActive)
        .modelCardChrome(isActive: isActive, isRecommended: info.recommended)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Modelo \(info.displayName), \(Fmt.bytes(info.approxBytes)), \(isDownloaded ? "baixado" : "não baixado")")
    }
}

// MARK: - Aba 2 · Inteligência

/// Frase de exemplo do teste — cobre verbo + data relativa + hora explícita.
/// Fica no escopo do arquivo para poder inicializar o @State sem isolamento.
private let defaultTestSentence = "Lembra de ligar pro dentista amanhã às 15h para remarcar a consulta"

private struct ExtractionTestOutcome: Equatable {
    var title: String
    var whenText: String?
    var kind: CaptureKind
    var phrase: String?
    var confidence: Double
    var elapsed: TimeInterval
}

@MainActor
private struct IntelligenceSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var llm: LLMService

    @State private var testOutcome: ExtractionTestOutcome?
    @State private var testError: String?
    @State private var testSentence = defaultTestSentence

    private var isOllama: Bool { store.settings.llmBackend == .ollama }

    var body: some View {
        SettingsScroll {
            SectionCard("Backend", systemImage: "brain") {
                SettingRow("Motor de linguagem",
                           description: "Sem LLM o app continua funcionando: cai no parser determinístico de datas e em heurísticas.") {
                    Picker("", selection: $store.settings.llmBackend) {
                        ForEach(LLMBackendID.allCases, id: \.self) { backend in
                            Text(backend.displayName).tag(backend)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 300)
                    .accessibilityLabel("Motor de linguagem")
                }

                if store.settings.llmBackend != .none {
                    Divider()

                    SettingRow(isOllama ? "URL do Ollama" : "URL do llama.cpp server",
                               description: isOllama ? "Padrão: http://127.0.0.1:11434" : "Padrão: http://127.0.0.1:8080",
                               vertical: true) {
                        TextField("http://127.0.0.1:11434",
                                  text: isOllama ? $store.settings.ollamaBaseURL : $store.settings.llamaServerBaseURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .accessibilityLabel("Endereço do servidor de LLM")
                    }

                    Divider()

                    SettingRow("Modelo ativo", description: "Precisa estar instalado no backend.", vertical: true) {
                        HStack(spacing: Theme.spacingS) {
                            TextField("qwen3:4b",
                                      text: isOllama ? $store.settings.ollamaModel : $store.settings.llamaServerModel)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .accessibilityLabel("Identificador do modelo ativo")
                            if !llm.installedModels.isEmpty {
                                Menu("Instalados") {
                                    ForEach(llm.installedModels, id: \.self) { name in
                                        Button(name) {
                                            if isOllama { store.settings.ollamaModel = name }
                                            else { store.settings.llamaServerModel = name }
                                        }
                                    }
                                }
                                .frame(maxWidth: 130)
                                .help("Escolher entre os modelos já instalados")
                            }
                        }
                    }

                    Divider()

                    StatusSummaryRow(
                        state: llm.readinessState.isReady ? .authorized : .notConfigured,
                        summary: llm.readinessState.summary,
                        issue: llm.readinessState.blockingIssue
                    ) {
                        AsyncButton("Verificar", systemImage: "arrow.clockwise") { await llm.refreshReadiness() }
                    }

                    if !llm.readinessState.isReady && isOllama {
                        Divider()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Ollama não respondeu. Instale e deixe rodando:")
                                .font(Theme.captionFont)
                                .foregroundStyle(.secondary)
                            CopyableText("brew install ollama && brew services start ollama",
                                         monospaced: true, lineLimit: 1, accessibilityName: "comando de instalação")
                        }
                        .standardTransition()
                    }
                }
            }

            if store.settings.llmBackend != .none {
                SectionCard("Modelos recomendados",
                            subtitle: "Todos rodam localmente. Escolha pelo equilíbrio entre qualidade em português e velocidade.",
                            systemImage: "square.stack.3d.up") {
                    if llm.isPulling {
                        ThinDownloadBar(progress: llm.pullProgress,
                                        title: llm.pullProgress.message.isEmpty ? "Baixando modelo…" : nil,
                                        onCancel: { llm.cancelPull() })
                            .standardTransition()
                        Divider()
                    }
                    ForEach(LLMService.catalog, id: \.id) { info in
                        LLMModelCard(
                            info: info,
                            isActive: activeModelID == info.id,
                            isInstalled: hasInstalledModel(info.id, in: llm.installedModels),
                            canPull: isOllama && !llm.isPulling,
                            onUse: { setActiveModel(info.id) },
                            onPull: { await pull(info) }
                        )
                    }
                    if !isOllama {
                        Text("O download automático só funciona com o Ollama. No llama.cpp server, carregue o modelo pelo próprio servidor.")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: llm.isPulling)

                SectionCard("Parâmetros", systemImage: "dial.medium") {
                    SettingRow("Temperatura", description: "Extração de dados pede valores baixos. 0,1 é o padrão.") {
                        HStack(spacing: Theme.spacingS) {
                            Slider(value: $store.settings.llmTemperature, in: 0...1, step: 0.05)
                                .frame(width: 180)
                                .accessibilityLabel("Temperatura")
                            Text(String(format: "%.2f", store.settings.llmTemperature))
                                .font(Theme.captionFont)
                                .monospacedDigit()
                                .frame(minWidth: 34, alignment: .trailing)
                        }
                    }

                    Divider()

                    SettingRow("Tempo limite", description: "Depois disso o app desiste da LLM e usa o parser determinístico.") {
                        HStack(spacing: Theme.spacingS) {
                            Slider(value: $store.settings.llmTimeoutSeconds, in: 10...180, step: 5)
                                .frame(width: 180)
                                .accessibilityLabel("Tempo limite em segundos")
                            Text("\(Int(store.settings.llmTimeoutSeconds)) s")
                                .font(Theme.captionFont)
                                .monospacedDigit()
                                .frame(minWidth: 44, alignment: .trailing)
                        }
                    }

                    Divider()

                    SettingRow("Desligar “thinking”",
                               description: "Modelos como o Qwen3 pensam em voz alta por padrão. Desligar corta bastante a latência.") {
                        Toggle("", isOn: $store.settings.llmDisableThinking)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .accessibilityLabel("Desligar modo thinking")
                    }
                }

                SectionCard("Testar extração",
                            subtitle: "Edite a frase, rode o modelo e veja a nota que ele criaria.",
                            systemImage: "checkmark.seal") {
                    TextField("Fale algo como “reunião com a Ana sexta às 10h”",
                              text: $testSentence, axis: .vertical)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Frase de teste")

                    HStack(spacing: Theme.spacingS) {
                        AsyncButton("Testar extração", systemImage: "play.fill") { await runTest() }
                            .buttonStyle(.borderedProminent)
                            .disabled(testSentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if testSentence != defaultTestSentence {
                            Button("Frase de exemplo") { testSentence = defaultTestSentence }
                                .buttonStyle(.link)
                                .font(Theme.captionFont)
                        }
                        if testOutcome != nil || testError != nil {
                            Button("Limpar") { testOutcome = nil; testError = nil }
                                .buttonStyle(.link)
                                .font(Theme.captionFont)
                        }
                        Spacer()
                    }

                    if let testError {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("A extração falhou", systemImage: "exclamationmark.triangle.fill")
                                .font(Theme.bodyFont.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text(testError)
                                .font(Theme.captionFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Sem LLM o app ainda cria a nota usando só o parser determinístico.")
                                .font(Theme.captionFont)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.spacingM)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                                .fill(Color.orange.opacity(0.10))
                        )
                        .standardTransition()
                    }

                    if let outcome = testOutcome {
                        ExtractionNotePreview(outcome: outcome)
                            .standardTransition()
                    }
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: testOutcome)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: testError)
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.llmBackend)
        .task { @MainActor in
            if store.settings.llmBackend != .none { await llm.refreshReadiness() }
        }
    }

    private var activeModelID: String {
        isOllama ? store.settings.ollamaModel : store.settings.llamaServerModel
    }

    private func setActiveModel(_ id: String) {
        if isOllama { store.settings.ollamaModel = id } else { store.settings.llamaServerModel = id }
    }

    private func pull(_ info: LLMModelInfo) async {
        do {
            try await llm.pullModel(info.id)
            setActiveModel(info.id)
            await llm.refreshReadiness()
        } catch is CancellationError {
            Log.info("pull de \(info.id) cancelado", category: "settings")
        } catch {
            Log.error(error, context: "baixando modelo LLM \(info.id)", category: "settings")
            env.show(error: error)
        }
    }

    private func runTest() async {
        testError = nil
        testOutcome = nil
        let sentence = testSentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sentence.isEmpty else { return }
        let now = Date()
        let started = Date()
        do {
            let intent = try await env.intentExtractor.extractIntent(transcript: sentence, now: now)
            let elapsed = Date().timeIntervalSince(started)

            // O DateParser é quem resolve datas — a LLM só descreve.
            let s = store.settings
            let parser = DateParser(now: now, defaultHour: s.defaultTimeOfDayHour, defaultMinute: s.defaultTimeOfDayMinute)
            let resolved = parser.resolve(intent.when) ?? parser.parse(sentence)

            let whenText: String?
            if let resolved {
                whenText = resolved.isAllDay
                    ? "\(Fmt.weekdayLong.string(from: resolved.date)) (dia inteiro)"
                    : Fmt.full.string(from: resolved.date)
            } else {
                whenText = nil
            }

            testOutcome = ExtractionTestOutcome(
                title: intent.title.isEmpty ? "(vazio)" : intent.title,
                whenText: whenText,
                kind: intent.kind,
                phrase: intent.when.phrase,
                confidence: intent.confidence,
                elapsed: elapsed
            )
        } catch {
            Log.error(error, context: "teste de extração", category: "settings")
            let appErr = error as? AppError
            testError = appErr?.errorDescription ?? error.localizedDescription
        }
    }
}

/// Resultado do teste apresentado como a nota que seria criada — KindIcon,
/// título e data resolvida — em vez de JSON cru.
@MainActor
private struct ExtractionNotePreview: View {
    let outcome: ExtractionTestOutcome

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(alignment: .center, spacing: Theme.spacingM) {
                KindIcon(kind: outcome.kind, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(outcome.title)
                        .font(Theme.titleFont)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        Image(systemName: "calendar.badge.clock")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(outcome.whenText ?? "sem data — vira nota simples")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: Theme.spacingS)
                Badge(kindDisplayName(outcome.kind),
                      systemImage: outcome.kind.symbolName,
                      color: Theme.accent(for: outcome.kind))
            }

            Divider()

            HStack(spacing: Theme.spacingL) {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(String(format: "%.2f s", outcome.elapsed))
                        .monospacedDigit()
                }
                Text(String(format: "Confiança %.0f%%", outcome.confidence * 100))
                    .monospacedDigit()
                if let phrase = outcome.phrase, !phrase.isEmpty {
                    Text("entendeu “\(phrase)”")
                        .italic()
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .font(Theme.captionFont)
            .foregroundStyle(.secondary)
        }
        .padding(Theme.spacingM)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .fill(Surf.subtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .strokeBorder(Color.green.opacity(0.35), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Prévia da nota: \(kindDisplayName(outcome.kind)) \(outcome.title), \(outcome.whenText ?? "sem data")")
    }
}

@MainActor
private struct LLMModelCard: View {
    let info: LLMModelInfo
    let isActive: Bool
    let isInstalled: Bool
    let canPull: Bool
    let onUse: () -> Void
    let onPull: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingS) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.spacingS) {
                Text(info.displayName)
                    .font(Theme.bodyFont.weight(.semibold))
                Text(info.id)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                if info.recommended {
                    Badge("Recomendado", systemImage: "star.fill", color: .accentColor)
                }
                Spacer(minLength: Theme.spacingS)
                if isInstalled {
                    Badge("Instalado", systemImage: "checkmark.circle.fill", color: .green)
                } else {
                    // Fica visível mesmo com o modelo ativo: avisa que o id
                    // configurado não existe no backend.
                    Badge("Não instalado", systemImage: "arrow.down.circle", color: .gray)
                }
                if isActive {
                    Badge("Em uso", systemImage: "checkmark", color: .accentColor, filled: true)
                }
            }

            Text(info.notes)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: Theme.spacingL) {
                StarsRow(value: info.multilingualQuality, label: "Qualidade em português")
                StarsRow(value: info.speed, label: "Velocidade", color: .green, symbol: "bolt.fill")
                Text("\(Fmt.bytes(info.approxBytes)) · \(info.contextTokens / 1000)k de contexto")
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }

            if !isInstalled || !isActive {
                HStack(spacing: Theme.spacingS) {
                    if isInstalled {
                        Button("Usar este", action: onUse)
                            .buttonStyle(.borderedProminent)
                    } else {
                        AsyncButton("Baixar via Ollama", systemImage: "arrow.down.circle", action: onPull)
                            .buttonStyle(.borderedProminent)
                            .disabled(!canPull)
                    }
                    Spacer()
                }
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: isActive)
        .modelCardChrome(isActive: isActive, isRecommended: info.recommended)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Modelo \(info.displayName), \(isInstalled ? "instalado" : "não instalado")")
    }
}

// MARK: - Aba 3 · Integrações

private struct CalendarOption: Identifiable, Hashable {
    let id: String
    let title: String
    let source: String
}

/// Ícone do provedor num quadradinho colorido — a mesma âncora visual do
/// KindIcon, aplicada às integrações.
private struct ProviderIconTile: View {
    let systemImage: String
    let color: Color
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(color.gradient)
            )
            .accessibilityHidden(true)
    }
}

@MainActor
private struct IntegrationsSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var sync: SyncCoordinator

    @State private var appleCalendars: [CalendarOption] = []
    @State private var reminderLists: [CalendarOption] = []
    @State private var googleCalendars: [CalendarOption] = []
    @State private var googleError: String?
    @State private var webhookSecret: String = ""
    @State private var webhookSecretSaved = false

    private func state(_ p: ProviderID) -> TargetAuthState {
        sync.targetStates[p] ?? .notDetermined
    }

    private func enabledBinding(_ p: ProviderID) -> Binding<Bool> {
        Binding(
            get: { store.settings.enabledProviders.contains(p) },
            set: { store.setProvider(p, enabled: $0) }
        )
    }

    var body: some View {
        SettingsScroll {
            // Apple Calendar
            SectionCard {
                providerHeader(.appleCalendar,
                               symbol: "calendar", tint: .red,
                               subtitle: "Compromissos com hora de início e fim vão para o app Calendário.")

                if state(.appleCalendar).isUsable {
                    Divider()
                    SettingRow("Calendário de destino", description: "Onde os compromissos serão criados.") {
                        Picker("", selection: $store.settings.appleCalendarIdentifier) {
                            Text("Padrão do sistema").tag("")
                            ForEach(appleCalendars) { cal in
                                Text("\(cal.title) — \(cal.source)").tag(cal.id)
                            }
                        }
                        .labelsHidden()
                        .frame(minWidth: 260)
                        .accessibilityLabel("Calendário de destino")
                    }
                }
            }

            // Apple Reminders
            SectionCard {
                providerHeader(.appleReminders,
                               symbol: "checklist", tint: .orange,
                               subtitle: "Lembretes e tarefas sem duração vão para o app Lembretes.")

                if state(.appleReminders).isUsable {
                    Divider()
                    SettingRow("Lista de destino", description: "Onde os lembretes serão criados.") {
                        Picker("", selection: $store.settings.appleRemindersListIdentifier) {
                            Text("Padrão do sistema").tag("")
                            ForEach(reminderLists) { list in
                                Text("\(list.title) — \(list.source)").tag(list.id)
                            }
                        }
                        .labelsHidden()
                        .frame(minWidth: 260)
                        .accessibilityLabel("Lista de lembretes de destino")
                    }
                }
            }

            // Google Calendar
            SectionCard {
                providerHeader(.googleCalendar,
                               symbol: "globe", tint: .blue,
                               subtitle: "Login por OAuth com PKCE, direto na sua conta. Nenhum servidor intermediário.",
                               showConnect: !store.settings.googleClientID.isEmpty)

                Divider()

                SettingRow("Client ID (tipo “App para computador”)",
                           description: "Sem client secret. O app usa PKCE com redirecionamento para 127.0.0.1.",
                           vertical: true) {
                    TextField("000000000000-xxxxxxxx.apps.googleusercontent.com", text: $store.settings.googleClientID)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .accessibilityLabel("Client ID do Google")
                }

                DisclosureGroup {
                    VStack(alignment: .leading, spacing: Theme.spacingS) {
                        howToStep(1, "Abra o Google Cloud Console e crie um projeto (ou escolha um existente).")
                        howToStep(2, "Em “APIs e serviços” → “Biblioteca”, procure por Google Calendar API e clique em Ativar.")
                        howToStep(3, "Em “APIs e serviços” → “Tela de permissão OAuth”, escolha Externo, preencha nome do app e e-mail de suporte.")
                        howToStep(4, "Ainda na tela de permissão, em “Usuários de teste”, adicione o seu próprio e-mail do Google.")
                        howToStep(5, "Em “Credenciais” → “Criar credenciais” → “ID do cliente OAuth”, escolha o tipo App para computador.")
                        howToStep(6, "Copie o “ID do cliente” (termina em .apps.googleusercontent.com) e cole no campo acima. O client secret não é usado.")
                        howToStep(7, "Clique em Conectar aqui em cima: o navegador vai abrir para você autorizar.")

                        Button {
                            openExternal("https://console.cloud.google.com/apis/credentials")
                        } label: {
                            Label("Abrir o Google Cloud Console", systemImage: "arrow.up.right.square")
                        }
                        .buttonStyle(.link)
                        .padding(.top, 2)
                    }
                    .padding(.top, Theme.spacingS)
                    .padding(.leading, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Como obter o Client ID", systemImage: "questionmark.circle")
                        .font(Theme.bodyFont)
                }

                if let googleError {
                    Label(googleError, systemImage: "exclamationmark.triangle.fill")
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                        .standardTransition()
                }

                if state(.googleCalendar).isUsable {
                    Divider()
                    if let email = (sync.target(for: .googleCalendar) as? GoogleCalendarTarget)?.connectedEmail {
                        HStack(spacing: Theme.spacingS) {
                            Image(systemName: "person.crop.circle.fill")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("Conectado como \(email)")
                                .font(Theme.captionFont)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                    }
                    SettingRow("Agenda de destino", description: "“primary” é a agenda principal da conta.") {
                        HStack(spacing: Theme.spacingS) {
                            Picker("", selection: $store.settings.googleCalendarID) {
                                Text("Agenda principal").tag("primary")
                                ForEach(googleCalendars) { cal in
                                    Text(cal.title).tag(cal.id)
                                }
                            }
                            .labelsHidden()
                            .frame(minWidth: 220)
                            .accessibilityLabel("Agenda do Google de destino")

                            AsyncButton("Atualizar lista", systemImage: "arrow.clockwise") { await loadGoogleCalendars() }
                        }
                    }
                }
            }

            // Arquivo .ics
            SectionCard {
                providerHeader(.ics,
                               symbol: "doc.badge.arrow.up", tint: .teal,
                               subtitle: "Gera um arquivo .ics por nota — serve para qualquer calendário que aceite importação.",
                               showConnect: false)

                Divider()

                FolderPickerRow(
                    "Pasta dos arquivos .ics",
                    description: "Deixe vazio para usar \(Paths.exports.path).",
                    path: $store.settings.icsExportDirectory,
                    placeholder: Paths.exports.path
                )
            }

            // Webhook
            SectionCard {
                providerHeader(.webhook,
                               symbol: "bolt.horizontal", tint: .purple,
                               subtitle: "Envia cada nota como JSON para o endereço abaixo (Zapier, n8n, seu próprio servidor).",
                               showConnect: false)

                Divider()

                SettingRow("URL do webhook", description: "POST com JSON. Timeout de 15 s e 2 novas tentativas.", vertical: true) {
                    TextField("https://exemplo.com/hooks/supernotes", text: $store.settings.webhookURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                        .accessibilityLabel("URL do webhook")
                }

                Divider()

                SettingRow("Segredo de assinatura",
                           description: "Guardado no Keychain. Quando presente, o corpo é assinado em HMAC-SHA256 no header X-SuperNotes-Signature.",
                           vertical: true) {
                    HStack(spacing: Theme.spacingS) {
                        SecureField("Opcional", text: $webhookSecret)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Segredo do webhook")
                        Button("Salvar") { saveWebhookSecret() }
                        if webhookSecretSaved {
                            Button("Remover", role: .destructive) { removeWebhookSecret() }
                        }
                    }
                }

                if webhookSecretSaved {
                    Label("Segredo guardado no Keychain.", systemImage: "lock.fill")
                        .font(Theme.captionFont)
                        .foregroundStyle(.green)
                        .standardTransition()
                }

                Divider()

                SettingRow("Incluir transcrição literal",
                           description: "Desligue se o destino não deve receber o áudio transcrito na íntegra.") {
                    Toggle("", isOn: $store.settings.webhookIncludeTranscript)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Incluir transcrição no webhook")
                }
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: sync.targetStates)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: webhookSecretSaved)
        .task { @MainActor in
            await sync.refreshStates()
            loadAppleLists()
            loadWebhookSecret()
            if state(.googleCalendar).isUsable { await loadGoogleCalendars() }
        }
    }

    private func howToStep(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: Theme.spacingS) {
            Text("\(n)")
                .font(Theme.captionFont.weight(.bold))
                .monospacedDigit()
                .foregroundStyle(Color.accentColor)
                .frame(minWidth: 18, minHeight: 18)
                .background(Circle().fill(Color.accentColor.opacity(0.14)))
            Text(text)
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    /// Linha-cabeçalho de um provedor: quadradinho de ícone, nome + descrição,
    /// Badge de estado e ações alinhadas à direita.
    @ViewBuilder
    private func providerHeader(
        _ p: ProviderID,
        symbol: String,
        tint: Color,
        subtitle: String,
        showConnect: Bool = true
    ) -> some View {
        HStack(alignment: .center, spacing: Theme.spacingM) {
            ProviderIconTile(systemImage: symbol, color: tint)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: Theme.spacingS) {
                    Text(p.displayName)
                        .font(Theme.bodyFont.weight(.semibold))
                    authBadge(for: state(p))
                }
                Text(subtitle)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: Theme.spacingS)

            Toggle("", isOn: enabledBinding(p))
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityLabel("Ativar \(p.displayName)")
                .help("Ativar ou desativar \(p.displayName)")

            if showConnect {
                if state(p).isUsable {
                    AsyncButton("Desconectar", systemImage: "xmark.circle", role: .destructive) {
                        await disconnect(p)
                    }
                } else {
                    AsyncButton("Conectar", systemImage: "link") { await connect(p) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func connect(_ p: ProviderID) async {
        googleError = nil
        let ok = await sync.requestAuthorization(for: p)
        if ok {
            store.setProvider(p, enabled: true)
        } else if p == .googleCalendar {
            googleError = "Não foi possível concluir a autorização. Confira o Client ID e tente de novo."
        }
        await sync.refreshStates()
        loadAppleLists()
        if p == .googleCalendar && state(.googleCalendar).isUsable { await loadGoogleCalendars() }
    }

    private func disconnect(_ p: ProviderID) async {
        // Só o Google tem sessão própria para encerrar; os demais só são desligados.
        if p == .googleCalendar, let target = sync.target(for: .googleCalendar) as? GoogleCalendarTarget {
            target.signOut()
            googleCalendars = []
        }
        store.setProvider(p, enabled: false)
        await sync.refreshStates()
    }

    private func loadAppleLists() {
        appleCalendars = EventKitTarget.availableCalendars().map {
            CalendarOption(id: $0.id, title: $0.title, source: $0.source)
        }
        reminderLists = EventKitTarget.availableReminderLists().map {
            CalendarOption(id: $0.id, title: $0.title, source: $0.source)
        }
    }

    private func loadGoogleCalendars() async {
        guard let target = sync.target(for: .googleCalendar) as? GoogleCalendarTarget else { return }
        do {
            let list = try await target.listCalendars()
            googleCalendars = list.map { CalendarOption(id: $0.id, title: $0.summary, source: $0.primary ? "principal" : "") }
            googleError = nil
        } catch {
            Log.error(error, context: "listando agendas do Google", category: "settings")
            googleError = (error as? AppError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func loadWebhookSecret() {
        if let existing = Keychain.get("webhook.secret"), !existing.isEmpty {
            webhookSecret = existing
            webhookSecretSaved = true
        } else {
            webhookSecretSaved = false
        }
    }

    private func saveWebhookSecret() {
        let trimmed = webhookSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { removeWebhookSecret(); return }
        do {
            try Keychain.set(trimmed, for: "webhook.secret")
            webhookSecretSaved = true
            env.show(Toast.success("Segredo salvo no Keychain."))
        } catch {
            Log.error(error, context: "salvando segredo do webhook", category: "settings")
            env.show(error: error)
        }
    }

    private func removeWebhookSecret() {
        Keychain.delete("webhook.secret")
        webhookSecret = ""
        webhookSecretSaved = false
    }
}

// MARK: - Aba 4 · Atalhos

/// Prévia do atalho em teclas desenhadas: cada modificador vira uma tecla
/// própria (⌥, ⇧…) e o nome da tecla fecha a sequência.
@MainActor
private struct KeycapPreview: View {
    let keyCode: UInt32
    let modifiers: UInt32
    var size: CGFloat = 32

    private static let modifierSymbols: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]

    /// Divide "⌥Space" em ["⌥", "Space"] preservando a ordem canônica.
    private var parts: [String] {
        let text = HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers)
        var result: [String] = []
        var key = ""
        for ch in text {
            if key.isEmpty && Self.modifierSymbols.contains(ch) {
                result.append(String(ch))
            } else {
                key.append(ch)
            }
        }
        if !key.isEmpty { result.append(key) }
        return result
    }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                keycap(part)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Atalho atual: \(HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers))")
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
            .padding(.horizontal, text.count > 1 ? 10 : 0)
            .frame(minWidth: size, minHeight: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(Surf.subtle)
                    .shadow(color: Color.black.opacity(0.18), radius: 0.5, y: 1)
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .strokeBorder(Surf.stroke, lineWidth: 1)
            )
    }
}

@MainActor
private struct ShortcutsSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var hotkeys: HotkeyManager

    var body: some View {
        SettingsScroll {
            SectionCard("Captura por voz", systemImage: "mic.circle") {
                // A estrela da aba: o atalho atual desenhado como teclas.
                HStack {
                    Spacer(minLength: 0)
                    VStack(spacing: 6) {
                        KeycapPreview(
                            keyCode: store.settings.hotkeyKeyCode,
                            modifiers: store.settings.hotkeyModifiers,
                            size: 36
                        )
                        Text(modeHint)
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, Theme.spacingS)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.hotkeyKeyCode)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.hotkeyModifiers)

                Divider()

                SettingRow("Atalho global ativo", description: "Desligue para usar só o ícone da barra de menus.") {
                    Toggle("", isOn: $store.settings.hotkeyEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar atalho global")
                        .onChange(of: store.settings.hotkeyEnabled) { env.installHotkeys() }
                }

                Divider()

                SettingRow("Atalho", description: "Clique no campo e pressione a combinação desejada.") {
                    ShortcutRecorderField(
                        keyCode: $store.settings.hotkeyKeyCode,
                        modifiers: $store.settings.hotkeyModifiers,
                        hotkeys: hotkeys,
                        onChange: { env.installHotkeys() }
                    )
                }

                Divider()

                SettingRow("Modo", description: modeDescription) {
                    Picker("", selection: $store.settings.hotkeyMode) {
                        ForEach(HotkeyMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 220)
                    .accessibilityLabel("Modo do atalho")
                    .onChange(of: store.settings.hotkeyMode) { env.installHotkeys() }
                }
            }

            SectionCard("Captura de texto selecionado", systemImage: "text.viewfinder") {
                SettingRow("Atalho ativo",
                           description: "Copia a seleção da janela ativa (ou o conteúdo da área de transferência) e transforma em nota.") {
                    Toggle("", isOn: $store.settings.textCaptureEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar atalho de captura de texto")
                        .onChange(of: store.settings.textCaptureEnabled) { env.installHotkeys() }
                }

                if store.settings.textCaptureEnabled {
                    Divider()
                    SettingRow("Atalho") {
                        HStack(spacing: Theme.spacingM) {
                            KeycapPreview(
                                keyCode: store.settings.textCaptureKeyCode,
                                modifiers: store.settings.textCaptureModifiers,
                                size: 26
                            )
                            ShortcutRecorderField(
                                keyCode: $store.settings.textCaptureKeyCode,
                                modifiers: $store.settings.textCaptureModifiers,
                                hotkeys: hotkeys,
                                onChange: { env.installHotkeys() }
                            )
                        }
                    }
                    .standardTransition()
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.textCaptureEnabled)

            SectionCard("Permissão de Acessibilidade", systemImage: "hand.raised") {
                StatusSummaryRow(
                    state: hotkeys.accessibilityGranted ? .authorized : .notDetermined,
                    summary: "Necessária para o modo “segurar modificador” e para copiar o texto selecionado de outros apps.",
                    issue: hotkeys.lastError
                ) {
                    if !hotkeys.accessibilityGranted {
                        Button("Conceder acesso…") { hotkeys.requestAccessibilityIfNeeded() }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }

            SectionCard("Gravação", systemImage: "waveform.badge.mic") {
                SettingRow("Duração mínima",
                           description: "Gravações mais curtas que isso são descartadas — evita disparo acidental.") {
                    HStack(spacing: Theme.spacingS) {
                        Slider(value: $store.settings.minimumRecordingSeconds, in: 0.2...2.0, step: 0.1)
                            .frame(width: 180)
                            .accessibilityLabel("Duração mínima da gravação")
                        Text(String(format: "%.1f s", store.settings.minimumRecordingSeconds))
                            .font(Theme.captionFont)
                            .monospacedDigit()
                            .frame(minWidth: 44, alignment: .trailing)
                    }
                }

                Divider()

                SettingRow("Bloco do modo reunião",
                           description: "A reunião é transcrita em pedaços deste tamanho enquanto você grava.") {
                    HStack(spacing: Theme.spacingS) {
                        Slider(value: $store.settings.meetingChunkSeconds, in: 10...120, step: 5)
                            .frame(width: 180)
                            .accessibilityLabel("Tamanho do bloco do modo reunião")
                        Text("\(Int(store.settings.meetingChunkSeconds)) s")
                            .font(Theme.captionFont)
                            .monospacedDigit()
                            .frame(minWidth: 44, alignment: .trailing)
                    }
                }
            }
        }
    }

    private var modeDescription: String {
        switch store.settings.hotkeyMode {
        case .pushToTalk: return "Segure o atalho enquanto fala; ao soltar, o áudio é transcrito."
        case .toggle: return "Um toque começa, outro toque encerra. Bom para gravações longas."
        case .modifierHold: return "Segure apenas o modificador (ex.: ⌥ direito). Exige permissão de Acessibilidade."
        }
    }

    /// Frase curta sob a prévia — muda com o modo escolhido.
    private var modeHint: String {
        switch store.settings.hotkeyMode {
        case .pushToTalk: return "Segure para gravar, solte para transcrever"
        case .toggle: return "Um toque começa, outro encerra"
        case .modifierHold: return "Segure só o modificador para gravar"
        }
    }
}

// MARK: - Aba 5 · Notificações

/// Chip de alarme padrão: seleção com accent suave e hover convidativo.
@MainActor
private struct AlarmChip: View {
    let minutes: Int
    let isOn: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                    .imageScale(.small)
                Text(minutesLabel(minutes))
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.spacingS)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(isOn
                          ? Color.accentColor.opacity(hovering ? 0.16 : 0.12)
                          : (hovering ? Color.primary.opacity(0.05) : Surf.subtle))
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor.opacity(0.5) : Surf.stroke, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: isOn)
        .accessibilityLabel(minutesLabel(minutes))
        .accessibilityAddTraits(isOn ? [.isButton, .isSelected] : .isButton)
    }
}

@MainActor
private struct NotificationsSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var notifications: NotificationScheduler
    @ObservedObject var digest: DigestScheduler

    @State private var pending: Int = 0
    @State private var digestPreview: String?

    private let alarmPresets = [0, 5, 10, 15, 30, 60, 120, 1440]
    private let hours = Array(0...23)

    var body: some View {
        SettingsScroll {
            // Quando o macOS recusa notificações (build ad-hoc), o usuário
            // precisa saber por quê e o que fazer — senão parece bug do app.
            if notifications.systemDeliveryUnavailable {
                SectionCard("Notificações do sistema indisponíveis",
                            systemImage: "exclamationmark.triangle.fill",
                            accent: .orange) {
                    VStack(alignment: .leading, spacing: Theme.spacingS) {
                        Text(notifications.unavailableReason
                             ?? "O macOS não está entregando notificações para este app.")
                            .font(Theme.bodyFont)
                            .fixedSize(horizontal: false, vertical: true)

                        Text("Seus lembretes continuam chegando de duas formas:")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)

                        deliveryChannelRow(
                            "Dentro do Super Notes, enquanto ele estiver aberto",
                            active: env.fallbackDelivery.isActive
                        )
                        deliveryChannelRow(
                            "Pelo Calendário ou Lembretes da Apple, mesmo com o app fechado",
                            active: env.sync.targetStates[.appleCalendar]?.isUsable == true
                                || env.sync.targetStates[.appleReminders]?.isUsable == true
                        )

                        Button("Conectar o Calendário") { env.selectedSettingsTab = .integrations }
                            .buttonStyle(.borderedProminent)
                            .padding(.top, 2)

                        Text("Para receber notificações do sistema, o app precisa ser assinado com um certificado Apple Developer.")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SectionCard("Notificações do sistema", systemImage: "bell.badge") {
                HStack(alignment: .top, spacing: Theme.spacingM) {
                    VStack(alignment: .leading, spacing: 4) {
                        authBadge(for: notifications.authState)
                        Text("\(pending) lembretes agendados no momento.")
                            .font(Theme.captionFont)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: Theme.spacingS)
                    AsyncButton("Atualizar", systemImage: "arrow.clockwise") { pending = await notifications.pendingCount() }
                    if !notifications.authState.isUsable {
                        AsyncButton("Pedir permissão", systemImage: "bell") {
                            await notifications.bootstrap()
                            pending = await notifications.pendingCount()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: notifications.authState)

                Divider()

                SettingRow("Notificar lembretes", description: "Com ações rápidas: Concluir, Adiar 10 min, 1 hora, Amanhã.") {
                    Toggle("", isOn: $store.settings.notificationsEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar notificações")
                }
            }

            SectionCard("Alarmes padrão",
                        subtitle: "Aplicados a toda nota nova que tenha data, e enviados também aos calendários.",
                        systemImage: "alarm") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: Theme.spacingS)], spacing: Theme.spacingS) {
                    ForEach(alarmPresets, id: \.self) { minutes in
                        AlarmChip(
                            minutes: minutes,
                            isOn: store.settings.defaultAlarmsMinutesBefore.contains(minutes),
                            action: { toggleAlarm(minutes) }
                        )
                    }
                }

                Divider()

                SettingRow("Duração padrão de compromissos", description: "Usada quando você não diz por quanto tempo.") {
                    Stepper(value: $store.settings.defaultEventDurationMinutes, in: 15...480, step: 15) {
                        Text("\(store.settings.defaultEventDurationMinutes) min")
                            .monospacedDigit()
                            .frame(minWidth: 60, alignment: .trailing)
                    }
                    .accessibilityLabel("Duração padrão em minutos")
                }

                Divider()

                SettingRow("Hora padrão do dia", description: "Quando você diz só o dia (“sexta”), o lembrete cai neste horário.") {
                    HStack(spacing: Theme.spacingXS) {
                        Picker("", selection: $store.settings.defaultTimeOfDayHour) {
                            ForEach(hours, id: \.self) { Text(String(format: "%02d", $0)).monospacedDigit().tag($0) }
                        }
                        .labelsHidden().frame(width: 66)
                        .accessibilityLabel("Hora padrão")
                        Text(":")
                        Picker("", selection: $store.settings.defaultTimeOfDayMinute) {
                            ForEach([0, 15, 30, 45], id: \.self) { Text(String(format: "%02d", $0)).monospacedDigit().tag($0) }
                        }
                        .labelsHidden().frame(width: 66)
                        .accessibilityLabel("Minuto padrão")
                    }
                }
            }

            SectionCard("Período silencioso", systemImage: "moon.zzz") {
                SettingRow("Ativar", description: "Lembretes que caírem nesse intervalo são empurrados para o fim dele.") {
                    Toggle("", isOn: $store.settings.quietHoursEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar período silencioso")
                }

                if store.settings.quietHoursEnabled {
                    Divider()
                    SettingRow("Intervalo") {
                        HStack(spacing: Theme.spacingS) {
                            Text("das")
                                .font(Theme.captionFont).foregroundStyle(.secondary)
                            Picker("", selection: $store.settings.quietHoursStartHour) {
                                ForEach(hours, id: \.self) { Text(String(format: "%02dh", $0)).monospacedDigit().tag($0) }
                            }
                            .labelsHidden().frame(width: 76)
                            .accessibilityLabel("Início do período silencioso")
                            Text("às")
                                .font(Theme.captionFont).foregroundStyle(.secondary)
                            Picker("", selection: $store.settings.quietHoursEndHour) {
                                ForEach(hours, id: \.self) { Text(String(format: "%02dh", $0)).monospacedDigit().tag($0) }
                            }
                            .labelsHidden().frame(width: 76)
                            .accessibilityLabel("Fim do período silencioso")
                        }
                    }
                    .standardTransition()
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.quietHoursEnabled)

            SectionCard("Resumo diário", systemImage: "sun.horizon") {
                SettingRow("Enviar resumo", description: "Uma notificação com os compromissos e pendências do dia.") {
                    Toggle("", isOn: $store.settings.digestEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar resumo diário")
                }

                if store.settings.digestEnabled {
                    Divider()
                    SettingRow("Horário") {
                        HStack(spacing: Theme.spacingXS) {
                            Picker("", selection: $store.settings.digestHour) {
                                ForEach(hours, id: \.self) { Text(String(format: "%02d", $0)).monospacedDigit().tag($0) }
                            }
                            .labelsHidden().frame(width: 66)
                            .accessibilityLabel("Hora do resumo")
                            Text(":")
                            Picker("", selection: $store.settings.digestMinute) {
                                ForEach([0, 15, 30, 45], id: \.self) { Text(String(format: "%02d", $0)).monospacedDigit().tag($0) }
                            }
                            .labelsHidden().frame(width: 66)
                            .accessibilityLabel("Minuto do resumo")
                        }
                    }

                    Divider()

                    HStack(spacing: Theme.spacingS) {
                        AsyncButton("Gerar agora", systemImage: "text.alignleft") {
                            digestPreview = await digest.generateNow()
                        }
                        if digestPreview != nil {
                            Button("Ocultar") { digestPreview = nil }
                                .buttonStyle(.link)
                                .font(Theme.captionFont)
                        }
                        Spacer()
                    }

                    if let preview = digestPreview {
                        CopyableText(preview, accessibilityName: "resumo do dia")
                            .standardTransition()
                    }
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.digestEnabled)
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: digestPreview)
        }
        .task { @MainActor in pending = await notifications.pendingCount() }
    }

    /// Linha de canal de entrega alternativo do banner: check verde quando ativo.
    private func deliveryChannelRow(_ text: String, active: Bool) -> some View {
        Label(text, systemImage: active ? "checkmark.circle.fill" : "circle")
            .font(Theme.captionFont)
            .foregroundStyle(active ? .green : .secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggleAlarm(_ minutes: Int) {
        var list = store.settings.defaultAlarmsMinutesBefore
        if let idx = list.firstIndex(of: minutes) { list.remove(at: idx) } else { list.append(minutes) }
        store.settings.defaultAlarmsMinutesBefore = list.sorted()
    }
}

// MARK: - Aba 6 · Privacidade

/// Barra proporcional de uso de disco: um segmento colorido por categoria,
/// com legenda alinhada (ícone em coluna fixa, valores em dígito tabular).
private struct DiskUsageBar: View {
    struct Segment: Identifiable, Equatable {
        var id: String { label }
        let label: String
        let bytes: Int64
        let color: Color
        let symbol: String
    }

    let segments: [Segment]

    private var total: Int64 { segments.reduce(0) { $0 + $1.bytes } }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            GeometryReader { geo in
                HStack(spacing: total > 0 ? 2 : 0) {
                    if total > 0 {
                        ForEach(segments) { seg in
                            if seg.bytes > 0 {
                                Rectangle()
                                    .fill(seg.color.gradient)
                                    .frame(width: max(3, geo.size.width * CGFloat(seg.bytes) / CGFloat(total)))
                            }
                        }
                    } else {
                        Rectangle().fill(Color.primary.opacity(0.06))
                    }
                }
            }
            .frame(height: 8)
            .clipShape(Capsule(style: .continuous))
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: segments)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Theme.spacingS) {
                ForEach(segments) { seg in
                    HStack(spacing: Theme.spacingS) {
                        Circle()
                            .fill(seg.color)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        Image(systemName: seg.symbol)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                            .accessibilityHidden(true)
                        Text(seg.label)
                            .font(Theme.bodyFont)
                        Spacer(minLength: Theme.spacingS)
                        if total > 0 {
                            Text("\(Int((Double(seg.bytes) / Double(total) * 100).rounded()))%")
                                .font(Theme.captionFont)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        Text(Fmt.bytes(seg.bytes))
                            .font(Theme.bodyFont)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(seg.label): \(Fmt.bytes(seg.bytes))")
                }
            }

            Divider()

            HStack {
                Text("Total")
                    .font(Theme.bodyFont.weight(.semibold))
                Spacer()
                Text(Fmt.bytes(total))
                    .font(Theme.bodyFont.weight(.semibold))
                    .monospacedDigit()
            }
            .accessibilityElement(children: .combine)
        }
    }
}

@MainActor
private struct PrivacySettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore

    @State private var audioBytes: Int64 = 0
    @State private var modelBytes: Int64 = 0
    @State private var notesBytes: Int64 = 0
    @State private var backups: [URL] = []

    var body: some View {
        SettingsScroll {
            SectionCard("Tudo fica no seu Mac", systemImage: "lock.shield") {
                Text("Áudio, transcrições, notas e modelos ficam em \(Paths.support.path). Nada é enviado para servidores do Super Notes — só para os destinos que você conectar (calendários, webhook).")
                    .font(Theme.bodyFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: Theme.spacingS) {
                    Button("Abrir pasta de dados") {
                        NSWorkspace.shared.open(Paths.support)
                    }
                    Button("Abrir log") {
                        let log = Log.logFile
                        if FileManager.default.fileExists(atPath: log.path) {
                            NSWorkspace.shared.open(log)
                        } else {
                            NSWorkspace.shared.open(Paths.logs)
                        }
                    }
                    Spacer()
                }
            }

            SectionCard("Uso de disco", systemImage: "internaldrive") {
                DiskUsageBar(segments: [
                    .init(label: "Áudios das capturas", bytes: audioBytes, color: .teal, symbol: "waveform"),
                    .init(label: "Modelos Whisper", bytes: modelBytes, color: .purple, symbol: "cpu"),
                    .init(label: "Notas e backups", bytes: notesBytes, color: .green, symbol: "note.text")
                ])

                Divider()

                HStack(spacing: Theme.spacingS) {
                    AsyncButton("Limpar áudios vencidos", systemImage: "clock.arrow.circlepath") {
                        await env.audioArchive.pruneExpired()
                        refreshUsage()
                    }
                    ConfirmDestructiveButton(
                        title: "Apagar todos os áudios",
                        confirmTitle: "Confirmar: apagar todos",
                        action: { wipeAllAudio() }
                    )
                    ConfirmDestructiveButton(
                        title: "Apagar modelos não usados",
                        confirmTitle: "Confirmar: apagar modelos",
                        action: { deleteUnusedModels() }
                    )
                    Spacer()
                }
                Text("As transcrições e as notas continuam intactas — só o arquivo de áudio é removido.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SectionCard("Áudio", systemImage: "mic") {
                SettingRow("Guardar o áudio original", description: "Permite reouvir a captura no detalhe da nota.") {
                    Toggle("", isOn: $store.settings.keepAudio)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Guardar áudio original")
                }

                if store.settings.keepAudio {
                    Divider()
                    SettingRow("Apagar depois de", description: "Limpeza automática na abertura do app.") {
                        Stepper(value: $store.settings.audioRetentionDays, in: 1...365) {
                            Text("\(store.settings.audioRetentionDays) dias")
                                .monospacedDigit()
                                .frame(minWidth: 70, alignment: .trailing)
                        }
                        .accessibilityLabel("Dias de retenção do áudio")
                    }
                    .standardTransition()
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: store.settings.keepAudio)

            SectionCard("Backups", systemImage: "clock.arrow.2.circlepath") {
                SettingRow("Backup automático", description: "Cópia rotativa das notas antes de cada gravação completa.") {
                    Toggle("", isOn: $store.settings.autoBackupEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Ativar backup automático")
                }

                Divider()

                SettingRow("Cópias mantidas") {
                    Stepper(value: $store.settings.backupRetentionCount, in: 1...50) {
                        Text("\(store.settings.backupRetentionCount)")
                            .monospacedDigit()
                            .frame(minWidth: 30, alignment: .trailing)
                    }
                    .accessibilityLabel("Número de backups mantidos")
                }

                Divider()

                HStack(spacing: Theme.spacingS) {
                    Button("Criar backup agora") { createBackup() }
                    Button("Atualizar lista") { refreshBackups() }
                    Spacer()
                }

                if backups.isEmpty {
                    Text("Nenhum backup ainda.")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 2) {
                        ForEach(backups.prefix(10), id: \.self) { url in
                            HStack(spacing: Theme.spacingS) {
                                Image(systemName: "doc.zipper")
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                    .accessibilityHidden(true)
                                Text(url.lastPathComponent)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: Theme.spacingS)
                                Button("Restaurar") { restore(url) }
                                    .buttonStyle(.link)
                                    .font(Theme.captionFont)
                                    .accessibilityLabel("Restaurar backup \(url.lastPathComponent)")
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([url])
                                } label: {
                                    Image(systemName: "folder")
                                }
                                .buttonStyle(.borderless)
                                .help("Mostrar no Finder")
                                .accessibilityLabel("Mostrar no Finder")
                            }
                            .padding(.vertical, 4)
                            .padding(.horizontal, Theme.spacingS)
                            .hoverHighlight(radius: Theme.radiusS)
                        }
                    }
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: backups)

            SectionCard("Exportar e importar", systemImage: "square.and.arrow.up") {
                HStack(spacing: Theme.spacingS) {
                    Button("Exportar JSON") { exportJSON() }
                    Button("Exportar Markdown") { exportMarkdown() }
                    Button("Exportar .ics") { exportICS() }
                    Spacer()
                }
                HStack(spacing: Theme.spacingS) {
                    Button("Importar JSON…") { importJSON() }
                    Spacer()
                }
                Text("O Markdown sai em formato Obsidian: um arquivo por nota, com frontmatter YAML.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { @MainActor in
            refreshUsage()
            refreshBackups()
        }
    }

    private func refreshUsage() {
        audioBytes = env.audioArchive.totalBytes()
        modelBytes = env.whisperModels.totalBytesOnDisk()
        notesBytes = fileBytes(Paths.notesFile) + fileBytes(Paths.indexFile) + directoryBytes(Paths.backups)
    }

    private func refreshBackups() {
        backups = env.exporter.availableBackups()
    }

    /// Tamanho de um arquivo isolado (0 se não existir).
    private func fileBytes(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// Soma rasa e barata dos arquivos de um diretório (backups são poucos).
    private func directoryBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else {
            return 0
        }
        return items.reduce(Int64(0)) { acc, item in
            let values = try? item.resourceValues(forKeys: [.fileSizeKey])
            return acc + Int64(values?.fileSize ?? 0)
        }
    }

    /// Remove o arquivo de áudio e limpa a referência na nota — assim o
    /// detalhe da nota não fica apontando para um arquivo inexistente.
    private func wipeAllAudio() {
        for note in env.noteStore.notes {
            guard let attachment = note.audio else { continue }
            env.audioArchive.delete(attachment)
            var updated = note
            updated.audio = nil
            env.noteStore.update(updated)
        }
        env.noteStore.saveNow()
        refreshUsage()
        env.show(Toast.success("Áudios apagados."))
    }

    private func deleteUnusedModels() {
        let active = store.settings.whisperModelID
        var removed = 0
        for model in env.whisperModels.installedModels() where model.id != active {
            env.whisperModels.delete(model.id)
            removed += 1
        }
        refreshUsage()
        env.show(removed > 0
                 ? Toast.success("\(removed) modelo(s) apagado(s).")
                 : Toast.info("Nenhum modelo extra para apagar."))
    }

    private func createBackup() {
        do {
            let url = try env.exporter.createBackup()
            refreshBackups()
            refreshUsage()
            env.show(Toast.success("Backup criado", url.lastPathComponent))
        } catch {
            Log.error(error, context: "criando backup", category: "settings")
            env.show(error: error)
        }
    }

    private func restore(_ url: URL) {
        do {
            let notes = try env.exporter.restoreBackup(url)
            // Mescla por id: atualiza o que existe, adiciona o que sumiu.
            for note in notes {
                if env.noteStore.note(id: note.id) != nil {
                    env.noteStore.update(note)
                } else {
                    env.noteStore.add(note)
                }
            }
            env.noteStore.saveNow()
            env.show(Toast.success("Backup restaurado", "\(notes.count) notas"))
        } catch {
            Log.error(error, context: "restaurando backup", category: "settings")
            env.show(error: error)
        }
    }

    private func exportJSON() {
        guard let url = savePanel(suggested: "supernotes.json") else { return }
        do {
            try env.exporter.exportJSON(notes: env.noteStore.notes, to: url)
            env.show(Toast.success("Exportado", url.lastPathComponent))
        } catch {
            Log.error(error, context: "exportando JSON", category: "settings")
            env.show(error: error)
        }
    }

    private func exportICS() {
        guard let url = savePanel(suggested: "supernotes.ics") else { return }
        do {
            try env.exporter.exportICS(notes: env.noteStore.notes, to: url)
            env.show(Toast.success("Exportado", url.lastPathComponent))
        } catch {
            Log.error(error, context: "exportando ICS", category: "settings")
            env.show(error: error)
        }
    }

    private func exportMarkdown() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Exportar"
        panel.message = "Escolha a pasta de destino do Markdown"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        do {
            let out = try env.exporter.exportMarkdown(notes: env.noteStore.notes, to: dir)
            env.show(Toast.success("Markdown exportado", out.lastPathComponent))
        } catch {
            Log.error(error, context: "exportando Markdown", category: "settings")
            env.show(error: error)
        }
    }

    private func importJSON() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Importar"
        panel.message = "Escolha um arquivo JSON exportado pelo Super Notes"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let notes = try env.exporter.importJSON(from: url)
            for note in notes {
                if env.noteStore.note(id: note.id) != nil {
                    env.noteStore.update(note)
                } else {
                    env.noteStore.add(note)
                }
            }
            env.noteStore.saveNow()
            env.show(Toast.success("Importado", "\(notes.count) notas"))
        } catch {
            Log.error(error, context: "importando JSON", category: "settings")
            env.show(error: error)
        }
    }

    private func savePanel(suggested: String) -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggested
        panel.canCreateDirectories = true
        panel.prompt = "Exportar"
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }
}

// MARK: - Aba 7 · Sobre

@MainActor
private struct AboutSettingsTab: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var updater: UpdateChecker

    @State private var lastCheckMessage: String?

    var body: some View {
        SettingsScroll {
            SectionCard {
                HStack(spacing: Theme.spacingL) {
                    appIcon
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("app.name"))
                            .font(.system(size: 22, weight: .bold, design: .rounded))
                        Text(L10n.t("app.tagline"))
                            .font(Theme.bodyFont)
                            .foregroundStyle(.secondary)
                        Text("Versão \(AppInfo.displayVersion)")
                            .font(Theme.captionFont)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                }
            }

            SectionCard("Atualizações", systemImage: "arrow.down.app") {
                SettingRow("Verificar automaticamente", description: "Só consulta a página de releases. Nada é instalado sem você mandar.") {
                    Toggle("", isOn: $store.settings.checkForUpdates)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .accessibilityLabel("Verificar atualizações automaticamente")
                }

                Divider()

                HStack(spacing: Theme.spacingS) {
                    AsyncButton("Verificar agora", systemImage: "arrow.clockwise") {
                        let hasUpdate = await updater.checkNow()
                        UpdatePromptController.shared.presentResult(checker: updater)
                        lastCheckMessage = hasUpdate
                            ? nil
                            : "Você já está na versão mais recente (\(AppInfo.version))."
                    }
                    Spacer()
                }

                if let version = updater.availableVersion {
                    Divider()
                    VStack(alignment: .leading, spacing: Theme.spacingS) {
                        HStack(spacing: Theme.spacingS) {
                            Badge("Nova versão \(version)", systemImage: "sparkles", color: .green, filled: true)
                            Spacer()
                            Button("Baixar") { updater.openDownloadPage() }
                                .buttonStyle(.borderedProminent)
                                .disabled(updater.downloadURL == nil)
                        }
                        if let notes = updater.releaseNotes, !notes.isEmpty {
                            ScrollView {
                                Text(notes)
                                    .font(Theme.captionFont)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(Theme.spacingS)
                            }
                            .frame(maxHeight: 140)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                                    .fill(Surf.subtle)
                            )
                        }
                    }
                    .standardTransition()
                } else if let lastCheckMessage {
                    Text(lastCheckMessage)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .standardTransition()
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: updater.availableVersion)
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: lastCheckMessage)

            SectionCard("Interface", systemImage: "macwindow") {
                SettingRow("Idioma da interface") {
                    Picker("", selection: $store.settings.uiLanguage) {
                        ForEach(UILanguage.allCases, id: \.self) { lang in
                            Text(lang.displayName).tag(lang)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 160)
                    .accessibilityLabel("Idioma da interface")
                }

                Divider()

                SettingRow("Ícone na barra de menus", description: "Acesso rápido à captura e aos itens de hoje.") {
                    Toggle("", isOn: $store.settings.showMenuBarIcon)
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("Mostrar ícone na barra de menus")
                }

                Divider()

                SettingRow("Esconder ícone do Dock", description: "Deixa o app só na barra de menus.") {
                    Toggle("", isOn: $store.settings.hideDockIcon)
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("Esconder ícone do Dock")
                }

                Divider()

                SettingRow("Abrir ao iniciar a sessão") {
                    Toggle("", isOn: $store.settings.launchAtLogin)
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("Abrir ao iniciar a sessão")
                }

                Divider()

                SettingRow("Confirmar antes de salvar", description: "Mostra a folha de revisão depois de cada captura.") {
                    Toggle("", isOn: $store.settings.confirmBeforeSaving)
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("Confirmar antes de salvar")
                }

                Divider()

                SettingRow("Perguntar quando faltar a data", description: "O app grava de novo só a resposta (“amanhã às 3”).") {
                    Toggle("", isOn: $store.settings.askFollowUpWhenMissing)
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("Perguntar quando faltar a data")
                }

                Divider()

                Button("Rever a introdução") { env.presentOnboarding() }
                    .buttonStyle(.link)
            }

            SectionCard("Links e licença", systemImage: "link") {
                HStack(spacing: Theme.spacingL) {
                    linkButton("Código no GitHub", systemImage: "chevron.left.forwardslash.chevron.right", url: AppInfo.repoURL)
                    linkButton("Site do projeto", systemImage: "globe", url: AppInfo.siteURL)
                    linkButton("Reportar um problema", systemImage: "ladybug", url: AppInfo.repoURL + "/issues")
                    Spacer()
                }

                Divider()

                Text("Super Notes é software livre distribuído sob a licença MIT. Ele usa apenas frameworks da Apple; whisper.cpp e Ollama, quando presentes, são programas independentes instalados por você e mantêm suas próprias licenças.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Ícone real do app quando disponível; símbolo com gradiente como reserva.
    @ViewBuilder
    private var appIcon: some View {
        if let icon = NSApplication.shared.applicationIconImage {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "waveform.circle.fill")
                .font(.system(size: 52))
                .foregroundStyle(
                    LinearGradient(colors: [.accentColor, .purple], startPoint: .topLeading, endPoint: .bottomTrailing)
                )
                .accessibilityHidden(true)
        }
    }

    /// Botão-link discreto: texto accent sem moldura, com tooltip do destino.
    private func linkButton(_ title: String, systemImage: String, url: String) -> some View {
        Button {
            openExternal(url)
        } label: {
            Label(title, systemImage: systemImage)
                .font(Theme.bodyFont)
        }
        .buttonStyle(.link)
        .help(url)
    }
}
