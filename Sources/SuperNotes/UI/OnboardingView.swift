import SwiftUI
import AppKit

// Introdução em 6 passos. Cada passo faz de verdade o que promete: pede a
// permissão, baixa o modelo, conecta o calendário. Nada é só ilustrativo.
// "Pular por enquanto" existe em todos os passos — o app funciona degradado
// (parser determinístico, motor da Apple) mesmo sem nenhum deles.

private let onboardingStepCount = 6

@MainActor
struct OnboardingView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var step = 0
    // Direção da navegação: define de que lado o próximo passo entra.
    @State private var goingForward = true

    private var isLastStep: Bool { step == onboardingStepCount - 1 }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            ScrollView {
                stepContent
                    .padding(Theme.spacingXL)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // .id força identidade nova a cada passo — é o que permite
                    // a transição de entrada/saída entre conteúdos.
                    .id(step)
                    .transition(stepTransition)
            }

            Divider()
            footer
        }
        .frame(minWidth: 620, idealWidth: 680, minHeight: 560, idealHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var stepContent: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            switch step {
            case 0: WelcomeStep()
            case 1: MicrophoneStep(recorder: env.audioRecorder)
            case 2: WhisperStep(store: env.settingsStore, models: env.whisperModels)
            case 3: IntelligenceStep(store: env.settingsStore, llm: env.llm)
            case 4: DestinationsStep(store: env.settingsStore, sync: env.sync, hotkeys: env.hotkeys)
            default: SummaryStep(store: env.settingsStore,
                                 recorder: env.audioRecorder,
                                 models: env.whisperModels,
                                 llm: env.llm,
                                 sync: env.sync)
            }
        }
    }

    /// Avançar desliza o conteúdo levemente para a esquerda; voltar, para a
    /// direita. O deslocamento é curto de propósito — sugestão de direção,
    /// não um carrossel.
    private var stepTransition: AnyTransition {
        let slide: CGFloat = 28
        let enter: CGFloat = goingForward ? slide : -slide
        return .asymmetric(
            insertion: .offset(x: enter).combined(with: .opacity),
            removal: .offset(x: -enter).combined(with: .opacity)
        )
    }

    private var header: some View {
        VStack(spacing: Theme.spacingS) {
            HStack {
                Text("Passo \(step + 1) de \(onboardingStepCount)")
                    .font(Theme.captionFont)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if !isLastStep {
                    Button("Configurar depois") { env.completeOnboarding() }
                        .buttonStyle(.link)
                        .font(Theme.captionFont)
                        .accessibilityHint("Fecha a introdução e usa os valores padrão")
                }
            }
            ThinProgressBar(fraction: Double(step + 1) / Double(onboardingStepCount))
                .accessibilityLabel("Progresso da introdução")
                .accessibilityValue("Passo \(step + 1) de \(onboardingStepCount)")
        }
        .padding(.horizontal, Theme.spacingXL)
        .padding(.vertical, Theme.spacingM)
    }

    private var footer: some View {
        HStack(spacing: Theme.spacingM) {
            if step > 0 {
                Button("Voltar") { retreat() }
            }
            if !isLastStep {
                Button("Pular por enquanto") { advance() }
                    .buttonStyle(.link)
                    .accessibilityHint("Vai para o próximo passo sem configurar este")
            }

            Spacer()

            Button(isLastStep ? "Começar a usar" : "Continuar") { advance() }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, Theme.spacingXL)
        .padding(.vertical, Theme.spacingM)
    }

    private func advance() {
        if isLastStep {
            env.completeOnboarding()
        } else {
            goingForward = true
            withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { step += 1 }
        }
    }

    private func retreat() {
        guard step > 0 else { return }
        goingForward = false
        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) { step -= 1 }
    }
}

// MARK: - Barra de progresso fina

/// Capsula de 4pt cujo preenchimento anima a cada passo. Mais discreta e mais
/// "utilitário de macOS" que a ProgressView linear padrão.
private struct ThinProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                Capsule(style: .continuous)
                    .fill(Color.accentColor)
                    .frame(width: max(8, geo.size.width * min(1, max(0, fraction))))
            }
        }
        .frame(height: 4)
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: fraction)
    }
}

// MARK: - Cabeçalho ilustrado dos passos

/// Herói do passo: símbolo grande com gradiente no PRÓPRIO glifo (nunca num
/// retângulo chapado), sobre um halo circular suave. Centralizado — é o ponto
/// focal; o conteúdo denso abaixo volta ao alinhamento à esquerda.
private struct StepHeader: View {
    let systemImage: String
    let title: String
    let subtitle: String
    var colors: [Color] = [.accentColor, .purple]
    /// Só o passo de boas-vindas usa o gradiente da marca.
    var brand = false

    private var glyphStyle: AnyShapeStyle {
        brand
            ? AnyShapeStyle(Theme.brandGradient)
            : AnyShapeStyle(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var haloStyle: AnyShapeStyle {
        brand
            ? AnyShapeStyle(Theme.brandGradient.opacity(0.14))
            : AnyShapeStyle(LinearGradient(colors: colors.map { $0.opacity(0.14) },
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    var body: some View {
        VStack(spacing: Theme.spacingM) {
            ZStack {
                Circle()
                    .fill(haloStyle)
                    .frame(width: 112, height: 112)
                Image(systemName: systemImage)
                    .font(.system(size: 54, weight: .medium))
                    .foregroundStyle(glyphStyle)
            }
            .accessibilityHidden(true)

            Text(title)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)

            Text(subtitle)
                .font(Theme.bodyFont)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 460)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct BulletRow: View {
    let systemImage: String
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            Image(systemName: systemImage)
                .font(.system(size: 15))
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.bodyFont.weight(.semibold))
                Text(detail)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Passo 1 · Boas-vindas

private struct WelcomeStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            StepHeader(
                systemImage: "waveform.circle.fill",
                title: "Bem-vindo ao \(L10n.t("app.name"))",
                subtitle: L10n.t("app.tagline") + " Segure um atalho, fale uma frase e o app transforma isso em lembrete, compromisso ou nota — sem tirar as mãos do que você estava fazendo.",
                brand: true
            )

            SectionCard("O que ele faz por você") {
                BulletRow(systemImage: "mic.fill",
                          title: "Captura por voz",
                          detail: "Segure o atalho, fale, solte. A transcrição roda local, no seu Mac.")
                BulletRow(systemImage: "brain",
                          title: "Entende o que você disse",
                          detail: "Título, tipo, pessoas e local saem de um modelo local. As datas são calculadas por um parser determinístico — nunca chutadas.")
                BulletRow(systemImage: "calendar.badge.plus",
                          title: "Coloca no lugar certo",
                          detail: "Calendário, Lembretes, Google Agenda, arquivo .ics ou um webhook seu.")
                BulletRow(systemImage: "lock.shield",
                          title: "Privado por construção",
                          detail: "Áudio, texto e modelos ficam em \(Paths.support.path).")
            }

            Text("Os próximos passos configuram permissão de microfone, modelos e destinos. Você pode pular qualquer um e ajustar depois em Ajustes.")
                .font(Theme.captionFont)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Passo 2 · Microfone

@MainActor
private struct MicrophoneStep: View {
    @ObservedObject var recorder: AudioRecorder
    @State private var authState: TargetAuthState = .notDetermined

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            StepHeader(
                systemImage: "mic.circle.fill",
                title: "Acesso ao microfone",
                subtitle: "Sem isso o app não consegue ouvir você. O áudio é gravado em WAV 16 kHz e transcrito localmente; nada sai do seu Mac.",
                colors: [.orange, .pink]
            )

            SectionCard("Estado da permissão") {
                HStack(spacing: Theme.spacingM) {
                    stateBadge
                    Spacer()
                    if authState == .authorized {
                        Label("Tudo certo", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(Theme.bodyFont)
                    } else if authState == .denied || authState == .restricted {
                        Button("Abrir Ajustes do Sistema") { openMicrophonePrivacy() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                    } else {
                        AsyncButton("Permitir microfone", systemImage: "mic.fill") {
                            _ = await recorder.requestPermission()
                            withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                                authState = recorder.permissionState()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }

                if authState == .denied || authState == .restricted {
                    Divider()
                    Text("A permissão foi negada antes. Abra Privacidade e Segurança → Microfone, ative o Super Notes e volte aqui.")
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Verificar de novo") {
                        withAnimation(Theme.Motion.ok(Theme.Motion.standard)) {
                            authState = recorder.permissionState()
                        }
                    }
                    .buttonStyle(.link)
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: authState)

            if authState == .authorized {
                SectionCard("Teste rápido") {
                    Text("Quando você segurar o atalho, uma janelinha flutuante mostra o nível do áudio assim:")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                    WaveformView(level: 0.55, barCount: 28, isActive: false)
                        .frame(height: 34)
                }
                .standardTransition()
            }
        }
        .onAppear { authState = recorder.permissionState() }
    }

    private var stateBadge: some View {
        switch authState {
        case .authorized: return Badge("Concedida", systemImage: "checkmark.circle.fill", color: .green)
        case .denied, .restricted: return Badge("Negada", systemImage: "xmark.circle.fill", color: .red)
        default: return Badge("Ainda não solicitada", systemImage: "questionmark.circle.fill", color: .orange)
        }
    }

    private func openMicrophonePrivacy() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else {
            Log.warn("URL de privacidade do microfone inválida", category: "onboarding")
            return
        }
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Passo 3 · Modelo Whisper

@MainActor
private struct WhisperStep: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var models: WhisperModelManager

    private var catalog: [WhisperModelInfo] { WhisperModelManager.catalog }
    private var suggested: WhisperModelInfo? {
        catalog.first(where: { $0.recommended }) ?? catalog.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            StepHeader(
                systemImage: "arrow.down.circle.fill",
                title: "Modelo de transcrição",
                subtitle: "O Whisper roda local e é o que dá qualidade em português. É um download único; depois disso funciona offline para sempre.",
                colors: [.blue, .teal]
            )

            if let suggested {
                SectionCard("Recomendado para você") {
                    OnboardingModelRow(
                        title: suggested.displayName,
                        subtitle: suggested.notes,
                        size: Fmt.bytes(suggested.approxBytes),
                        isReady: models.isDownloaded(suggested.id),
                        readyLabel: "Baixado",
                        pendingLabel: "Não baixado",
                        highlighted: true
                    )

                    if let progress = models.downloads[suggested.id], progress.isActive {
                        ProgressBarRow(progress, title: "Baixando \(suggested.displayName)",
                                       onCancel: { models.cancelDownload(suggested.id) })
                            .standardTransition()
                    }

                    HStack(spacing: Theme.spacingS) {
                        if models.isDownloaded(suggested.id) {
                            Label("Pronto para usar", systemImage: "checkmark.circle.fill")
                                .font(Theme.bodyFont)
                                .foregroundStyle(.green)
                        } else {
                            AsyncButton("Baixar (\(Fmt.bytes(suggested.approxBytes)))", systemImage: "arrow.down.circle") {
                                await download(suggested)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(models.downloads[suggested.id]?.isActive == true)
                        }
                        Spacer()
                    }
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard),
                           value: models.downloads[suggested.id]?.isActive == true)
            }

            SectionCard("Outros modelos", subtitle: "Escolha um menor se o seu Mac tiver pouco espaço ou pouca memória.") {
                ForEach(catalog.filter { $0.id != suggested?.id }, id: \.id) { info in
                    VStack(alignment: .leading, spacing: Theme.spacingS) {
                        OnboardingModelRow(
                            title: info.displayName,
                            subtitle: info.notes,
                            size: Fmt.bytes(info.approxBytes),
                            isReady: models.isDownloaded(info.id),
                            readyLabel: "Baixado",
                            pendingLabel: "Não baixado",
                            highlighted: false
                        )
                        if let progress = models.downloads[info.id], progress.isActive {
                            ProgressBarRow(progress, title: "Baixando \(info.displayName)",
                                           onCancel: { models.cancelDownload(info.id) })
                                .standardTransition()
                        }
                        HStack {
                            if models.isDownloaded(info.id) {
                                Button("Usar este") { store.settings.whisperModelID = info.id }
                                    .buttonStyle(.link)
                            } else {
                                AsyncButton("Baixar", systemImage: "arrow.down.circle") { await download(info) }
                                    .disabled(models.downloads[info.id]?.isActive == true)
                            }
                            Spacer()
                        }
                    }
                    Divider()
                }

                Text("Sem nenhum modelo, o app usa o reconhecimento de fala da Apple — funciona, mas erra mais em frases longas e com ruído.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func download(_ info: WhisperModelInfo) async {
        do {
            _ = try await models.download(info.id)
            store.settings.whisperModelID = info.id
            store.settings.transcriptionEngine = .whisperCpp
        } catch is CancellationError {
            Log.info("download cancelado no onboarding: \(info.id)", category: "onboarding")
        } catch {
            Log.error(error, context: "onboarding baixando \(info.id)", category: "onboarding")
            env.show(error: error)
        }
    }
}

/// Linha compacta de modelo usada nos passos 3 e 4.
private struct OnboardingModelRow: View {
    let title: String
    let subtitle: String
    let size: String
    let isReady: Bool
    let readyLabel: String
    let pendingLabel: String
    let highlighted: Bool

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: Theme.spacingS) {
                    Text(title).font(Theme.bodyFont.weight(.semibold))
                    Text(size)
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if highlighted {
                        Badge("Recomendado", systemImage: "star.fill", color: .accentColor, filled: true)
                    }
                }
                Text(subtitle)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.spacingS)
            if isReady {
                Badge(readyLabel, systemImage: "checkmark.circle.fill", color: .green)
            } else {
                Badge(pendingLabel, systemImage: "arrow.down.circle", color: .gray)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Passo 4 · Inteligência (Ollama)

@MainActor
private struct IntelligenceStep: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var llm: LLMService

    private var catalog: [LLMModelInfo] { LLMService.catalog }
    private var suggested: LLMModelInfo? {
        catalog.first(where: { $0.recommended }) ?? catalog.first
    }

    private func isInstalled(_ id: String) -> Bool {
        if llm.installedModels.contains(id) { return true }
        let withLatest = id.contains(":") ? id : id + ":latest"
        if llm.installedModels.contains(withLatest) { return true }
        return llm.installedModels.contains { $0.hasPrefix(id + ":") }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            StepHeader(
                systemImage: "brain.head.profile",
                title: "Modelo de linguagem local",
                subtitle: "É ele que separa “ligar pro dentista” do “amanhã às 15h” e escolhe o tipo da nota. Também roda no seu Mac, via Ollama. Opcional: sem ele o app usa um parser determinístico.",
                colors: [.purple, .indigo]
            )

            SectionCard("Ollama") {
                HStack(alignment: .top, spacing: Theme.spacingM) {
                    VStack(alignment: .leading, spacing: 4) {
                        if llm.readinessState.isReady {
                            Badge("Rodando", systemImage: "checkmark.circle.fill", color: .green)
                        } else {
                            Badge("Não encontrado", systemImage: "xmark.circle.fill", color: .orange)
                        }
                        Text(llm.readinessState.summary)
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: Theme.spacingS)
                    AsyncButton("Verificar", systemImage: "arrow.clockwise") { await llm.refreshReadiness() }
                }

                if !llm.readinessState.isReady {
                    Divider()
                    Text("Instale o Ollama e deixe o serviço rodando. Depois clique em Verificar.")
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                    CopyableText("brew install ollama && brew services start ollama",
                                 monospaced: true, lineLimit: 1, accessibilityName: "comando de instalação")
                    Button("Abrir ollama.com") {
                        if let url = URL(string: "https://ollama.com/download") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.link)
                }
            }

            if let suggested {
                SectionCard("Modelo recomendado") {
                    OnboardingModelRow(
                        title: suggested.displayName,
                        subtitle: suggested.notes,
                        size: Fmt.bytes(suggested.approxBytes),
                        isReady: isInstalled(suggested.id),
                        readyLabel: "Instalado",
                        pendingLabel: "Não instalado",
                        highlighted: true
                    )

                    HStack(spacing: Theme.spacingL) {
                        StarsRow(value: suggested.multilingualQuality, label: "Qualidade em português")
                        StarsRow(value: suggested.speed, label: "Velocidade", color: .green, symbol: "bolt.fill")
                        Spacer(minLength: 0)
                    }

                    if llm.isPulling {
                        ProgressBarRow(llm.pullProgress, title: "Baixando modelo", onCancel: { llm.cancelPull() })
                            .standardTransition()
                    }

                    HStack(spacing: Theme.spacingS) {
                        if isInstalled(suggested.id) {
                            Label("Pronto para usar", systemImage: "checkmark.circle.fill")
                                .font(Theme.bodyFont)
                                .foregroundStyle(.green)
                        } else {
                            AsyncButton("Baixar via Ollama (\(Fmt.bytes(suggested.approxBytes)))", systemImage: "arrow.down.circle") {
                                await pull(suggested)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(!llm.readinessState.isReady || llm.isPulling)
                        }
                        Spacer()
                    }
                }
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: llm.isPulling)

                SectionCard("Alternativas", subtitle: "Modelos menores para Macs com menos memória.") {
                    ForEach(catalog.filter { $0.id != suggested.id }, id: \.id) { info in
                        VStack(alignment: .leading, spacing: Theme.spacingS) {
                            OnboardingModelRow(
                                title: info.displayName,
                                subtitle: info.notes,
                                size: Fmt.bytes(info.approxBytes),
                                isReady: isInstalled(info.id),
                                readyLabel: "Instalado",
                                pendingLabel: "Não instalado",
                                highlighted: false
                            )
                            HStack(spacing: Theme.spacingL) {
                                StarsRow(value: info.multilingualQuality, label: "Português")
                                StarsRow(value: info.speed, label: "Velocidade", color: .green, symbol: "bolt.fill")
                                Spacer(minLength: 0)
                                if isInstalled(info.id) {
                                    Button("Usar este") { store.settings.ollamaModel = info.id }
                                        .buttonStyle(.link)
                                } else {
                                    AsyncButton("Baixar") { await pull(info) }
                                        .disabled(!llm.readinessState.isReady || llm.isPulling)
                                }
                            }
                        }
                        Divider()
                    }
                }
            }
        }
        .task { @MainActor in await llm.refreshReadiness() }
    }

    private func pull(_ info: LLMModelInfo) async {
        do {
            try await llm.pullModel(info.id)
            store.settings.ollamaModel = info.id
            store.settings.llmBackend = .ollama
            await llm.refreshReadiness()
        } catch is CancellationError {
            Log.info("pull cancelado no onboarding: \(info.id)", category: "onboarding")
        } catch {
            Log.error(error, context: "onboarding baixando LLM \(info.id)", category: "onboarding")
            env.show(error: error)
        }
    }
}

// MARK: - Passo 5 · Calendário e atalho

@MainActor
private struct DestinationsStep: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: SettingsStore
    @ObservedObject var sync: SyncCoordinator
    @ObservedObject var hotkeys: HotkeyManager

    private func state(_ p: ProviderID) -> TargetAuthState { sync.targetStates[p] ?? .notDetermined }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            StepHeader(
                systemImage: "calendar.badge.checkmark",
                title: "Destino e atalho",
                subtitle: "Escolha para onde os compromissos vão e qual combinação de teclas inicia a captura. Dá para mudar tudo depois em Ajustes.",
                colors: [.green, .mint]
            )

            SectionCard("Calendário e Lembretes da Apple") {
                providerRow(.appleCalendar, detail: "Compromissos com hora de início e fim.")
                Divider()
                providerRow(.appleReminders, detail: "Lembretes e tarefas sem duração.")
                Divider()
                Text("Você também pode conectar o Google Agenda, gerar arquivos .ics ou disparar um webhook — tudo em Ajustes → Integrações.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            SectionCard("Atalho de captura") {
                SettingRow("Combinação de teclas",
                           description: "Clique no campo e pressione o atalho. O padrão é ⌥Espaço.") {
                    ShortcutRecorderField(
                        keyCode: $store.settings.hotkeyKeyCode,
                        modifiers: $store.settings.hotkeyModifiers,
                        hotkeys: hotkeys,
                        onChange: { env.installHotkeys() }
                    )
                }

                Divider()

                SettingRow("Modo", description: "“Segurar para falar” é o mais rápido no dia a dia.") {
                    Picker("", selection: $store.settings.hotkeyMode) {
                        ForEach(HotkeyMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 210)
                    .accessibilityLabel("Modo do atalho")
                    .onChange(of: store.settings.hotkeyMode) { env.installHotkeys() }
                }

                if !hotkeys.accessibilityGranted {
                    Divider()
                    HStack(alignment: .top, spacing: Theme.spacingM) {
                        Text("Para o modo “segurar modificador” e para capturar texto selecionado de outros apps, o macOS pede permissão de Acessibilidade.")
                            .font(Theme.captionFont)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Theme.spacingS)
                        Button("Conceder…") { hotkeys.requestAccessibilityIfNeeded() }
                    }
                }

                if let err = hotkeys.lastError {
                    Text(err)
                        .font(Theme.captionFont)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .task { @MainActor in await sync.refreshStates() }
    }

    @ViewBuilder
    private func providerRow(_ p: ProviderID, detail: String) -> some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            VStack(alignment: .leading, spacing: 3) {
                Text(p.displayName).font(Theme.bodyFont.weight(.semibold))
                Text(detail)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.spacingS)
            if state(p).isUsable {
                Badge("Conectado", systemImage: "checkmark.circle.fill", color: .green)
            } else {
                AsyncButton("Conectar", systemImage: "link") {
                    let ok = await sync.requestAuthorization(for: p)
                    if ok { store.setProvider(p, enabled: true) }
                    await sync.refreshStates()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }
}

// MARK: - Passo 6 · Tudo pronto

/// Fecho da introdução: checkmark que se desenha + resumo honesto do que ficou
/// configurado. Cada linha reflete o estado REAL — nada de fingir sucesso.
@MainActor
private struct SummaryStep: View {
    @ObservedObject var store: SettingsStore
    @ObservedObject var recorder: AudioRecorder
    @ObservedObject var models: WhisperModelManager
    @ObservedObject var llm: LLMService
    @ObservedObject var sync: SyncCoordinator

    private var micOK: Bool { recorder.permissionState() == .authorized }
    private var whisperOK: Bool {
        WhisperModelManager.catalog.contains { models.isDownloaded($0.id) }
    }
    private var llmOK: Bool { llm.readinessState.isReady && !llm.installedModels.isEmpty }
    private var providersOK: Bool {
        sync.targetStates.values.contains { $0.isUsable }
    }
    private var hotkeyLabel: String {
        HotkeyManager.describe(keyCode: store.settings.hotkeyKeyCode,
                               modifiers: store.settings.hotkeyModifiers)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingL) {
            VStack(spacing: Theme.spacingM) {
                AnimatedCheckmark(size: 96)
                    .accessibilityHidden(true)

                Text("Tudo pronto")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)

                Text("Segure \(hotkeyLabel), fale a frase inteira — com o “quando” incluído — e solte. O resto é com o app.")
                    .font(Theme.bodyFont)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
            }
            .frame(maxWidth: .infinity)

            SectionCard("O que ficou configurado") {
                summaryRow(ok: micOK, okText: "Microfone liberado",
                           pendingText: "Microfone pendente — o app não consegue ouvir você ainda",
                           systemImage: "mic.fill")
                Divider()
                summaryRow(ok: whisperOK, okText: "Modelo Whisper baixado — transcrição local de qualidade",
                           pendingText: "Sem modelo Whisper — usando o reconhecimento da Apple",
                           systemImage: "waveform")
                Divider()
                summaryRow(ok: llmOK, okText: "Modelo de linguagem pronto via Ollama",
                           pendingText: "Sem modelo de linguagem — usando o parser determinístico",
                           systemImage: "brain")
                Divider()
                summaryRow(ok: providersOK, okText: "Destino conectado — capturas vão direto para o lugar certo",
                           pendingText: "Nenhum destino conectado — as notas ficam só no app por enquanto",
                           systemImage: "calendar")
                Divider()
                summaryRow(ok: true, okText: "Atalho de captura: \(hotkeyLabel)",
                           pendingText: "", systemImage: "keyboard")

                Text("Qualquer item pendente pode ser resolvido depois em Ajustes.")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { @MainActor in
            await sync.refreshStates()
            await llm.refreshReadiness()
        }
    }

    @ViewBuilder
    private func summaryRow(ok: Bool, okText: String, pendingText: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            Image(systemName: systemImage)
                .font(.system(size: 14))
                .foregroundStyle(ok ? Color.green : Color.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            Text(ok ? okText : pendingText)
                .font(Theme.bodyFont)
                .foregroundStyle(ok ? Color.primary : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.spacingS)
            Image(systemName: ok ? "checkmark.circle.fill" : "minus.circle")
                .foregroundStyle(ok ? Color.green : Color.secondary)
                .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(ok ? "configurado" : "pendente")
    }
}

/// Checkmark que se desenha: círculo primeiro, traço do check em seguida.
/// Com "Reduzir movimento" ativo, aparece já desenhado (Motion.ok devolve nil).
private struct AnimatedCheckmark: View {
    var size: CGFloat = 96
    @State private var drawn = false

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.green.opacity(0.12))
            Circle()
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Color.green, style: StrokeStyle(lineWidth: size * 0.055, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .padding(size * 0.06)
                .animation(Theme.Motion.ok(Theme.Motion.emphasized), value: drawn)
            CheckmarkShape()
                .trim(from: 0, to: drawn ? 1 : 0)
                .stroke(Color.green, style: StrokeStyle(lineWidth: size * 0.07, lineCap: .round, lineJoin: .round))
                .padding(size * 0.26)
                // Pequeno atraso para o check começar quando o círculo já
                // fechou boa parte da volta — leitura natural do gesto.
                .animation(Theme.Motion.ok(Theme.Motion.emphasized).map { $0.delay(0.22) }, value: drawn)
        }
        .frame(width: size, height: size)
        .onAppear { drawn = true }
    }
}

private struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + rect.width * 0.06, y: rect.minY + rect.height * 0.55))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.86))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.94, y: rect.minY + rect.height * 0.16))
        return p
    }
}
