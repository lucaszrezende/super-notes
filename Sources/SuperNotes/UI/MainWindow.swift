import SwiftUI
import AppKit

// MARK: - Janela principal

/// Janela principal do app: sidebar de navegação (MainTab), campo de busca no
/// topo, conteúdo da aba selecionada, barra de status no rodapé e overlay de
/// toast. Cada subview recebe explicitamente o `ObservableObject` que precisa
/// observar, porque o `AppEnvironment` só repropaga mudanças do `SettingsStore`.
struct MainWindowView: View {
    @EnvironmentObject private var env: AppEnvironment

    /// Texto do campo de busca do topo — compartilhado com a aba de busca.
    @State private var searchQuery: String = ""
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MainSidebar(store: env.noteStore)
                .navigationSplitViewColumnWidth(min: 200, ideal: 210, max: 260)
        } detail: {
            MainDetailPane(searchQuery: $searchQuery)
        }
        .frame(minWidth: 900, minHeight: 560)
        .overlay(alignment: .bottomTrailing) {
            // Canto inferior direito, com margem — longe do conteúdo e do rodapé.
            ToastOverlay(toast: env.toast)
                .padding(Theme.spacingL)
        }
        .onAppear { env.isMainWindowVisible = true }
        .onDisappear { env.isMainWindowVisible = false }
    }
}

// MARK: - Sidebar

private struct MainSidebar: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var store: NoteStore

    /// Contagem barata (sem ordenar) do que ainda está aberto na Entrada.
    private var inboxCount: Int {
        store.notes.reduce(into: 0) { acc, n in if n.status == .open { acc += 1 } }
    }

    /// Quantos itens abertos já passaram do prazo — muda a cor do badge.
    private var overdueCount: Int {
        let now = Date()
        return store.notes.reduce(into: 0) { acc, n in
            if n.status == .open, let due = n.dueDate, due < now { acc += 1 }
        }
    }

    private var selection: Binding<MainTab?> {
        Binding(
            get: { env.selectedTab },
            set: { if let tab = $0 { env.selectedTab = tab } }
        )
    }

    var body: some View {
        List(selection: selection) {
            Section(L10n.t("app.name")) {
                ForEach(MainTab.allCases) { tab in
                    row(for: tab)
                        .tag(tab)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom) {
            captureButton
        }
    }

    private func row(for tab: MainTab) -> some View {
        HStack(spacing: 0) {
            Label {
                Text(tab.title)
            } icon: {
                // Aba selecionada carrega o accent; as demais ficam neutras
                // para o olho achar "onde estou" sem ler nada.
                Image(systemName: tab.symbolName)
                    .foregroundStyle(env.selectedTab == tab ? Color.accentColor : Color.secondary)
            }
            Spacer(minLength: Theme.spacingS)
            if tab == .inbox && inboxCount > 0 {
                inboxBadge
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: env.selectedTab)
    }

    /// Pílula de contagem da Entrada. Dígitos monoespaçados para o layout não
    /// pular quando o número muda; vermelho discreto quando há atrasados.
    private var inboxBadge: some View {
        Text("\(inboxCount)")
            .font(Theme.captionFont)
            .monospacedDigit()
            .foregroundStyle(overdueCount > 0 ? Color.red : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(
                Capsule(style: .continuous)
                    .fill(overdueCount > 0 ? Color.red.opacity(0.12) : Color.primary.opacity(0.07))
            )
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: inboxCount)
            .help(overdueCount > 0
                  ? "\(inboxCount) em aberto · \(overdueCount) atrasado(s)"
                  : "\(inboxCount) em aberto")
            .accessibilityLabel(overdueCount > 0
                                ? "\(inboxCount) itens em aberto, \(overdueCount) atrasados"
                                : "\(inboxCount) itens em aberto")
    }

    private var captureButton: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                Task { @MainActor in await env.capture.beginVoiceCapture() }
            } label: {
                Label(L10n.t("menu.newCapture"), systemImage: "mic.fill")
                    .font(Theme.bodyFont.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(
                        // Único lugar da janela com o gradiente da marca:
                        // o botão primário de captura.
                        RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                            .fill(Theme.brandGradient)
                    )
                    .shadow(color: Theme.Elevation.card.color,
                            radius: Theme.Elevation.card.radius,
                            y: Theme.Elevation.card.y)
                    .contentShape(RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
            .help("Iniciar uma captura por voz (⌘N)")
            .padding(Theme.spacingS)
        }
        .background(.bar)
    }
}

// MARK: - Painel de conteúdo

private struct MainDetailPane: View {
    @EnvironmentObject private var env: AppEnvironment
    @Binding var searchQuery: String

    var body: some View {
        VStack(spacing: 0) {
            TopSearchBar(query: $searchQuery)
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            StatusBarView(
                settings: env.settingsStore,
                sync: env.sync,
                transcription: env.transcription
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        switch env.selectedTab {
        case .inbox:    NotesListView(scope: .inbox)
        case .agenda:   AgendaView()
        case .notes:    NotesListView(scope: .all)
        case .meetings: MeetingsView()
        case .search:   SearchView(query: $searchQuery)
        case .settings: SettingsView()
        }
    }
}

// MARK: - Barra de busca do topo

private struct TopSearchBar: View {
    @EnvironmentObject private var env: AppEnvironment
    @Binding var query: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: Theme.spacingS) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(L10n.t("nav.search"), text: $query)
                .textFieldStyle(.plain)
                .focused($focused)
                .onSubmit { env.selectedTab = .search }
                .onChange(of: query) { _, newValue in
                    // Digitar no topo leva direto para a aba de busca.
                    if !newValue.trimmingCharacters(in: .whitespaces).isEmpty,
                       env.selectedTab != .search {
                        env.selectedTab = .search
                    }
                }
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Limpar busca")
                .accessibilityLabel("Limpar busca")
            } else if !focused {
                // Dica de atalho, no estilo Raycast: some ao focar.
                Text("⌘F")
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                .stroke(Color.secondary.opacity(focused ? 0.45 : 0.18), lineWidth: 1)
        )
        .animation(Theme.Motion.ok(Theme.Motion.quick), value: focused)
        .background(
            // Botão invisível só para o atalho ⌘F focar o campo.
            Button("") { focused = true }
                .keyboardShortcut("f", modifiers: .command)
                .buttonStyle(.plain)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
    }
}

// MARK: - Barra de status

private struct StatusBarView: View {
    @EnvironmentObject private var env: AppEnvironment
    @ObservedObject var settings: SettingsStore
    @ObservedObject var sync: SyncCoordinator
    @ObservedObject var transcription: TranscriptionService

    private var engineLabel: String {
        switch settings.settings.transcriptionEngine {
        case .whisperCpp:
            let model = settings.settings.whisperModelID
            return model.isEmpty ? "Whisper" : "Whisper · \(model)"
        case .appleSpeech:
            return "Reconhecimento da Apple"
        }
    }

    private var llmLabel: String {
        let s = settings.settings
        switch s.llmBackend {
        case .ollama: return s.ollamaModel.isEmpty ? "Ollama" : s.ollamaModel
        case .llamaServer: return s.llamaServerModel.isEmpty ? "llama.cpp" : s.llamaServerModel
        case .none: return "Sem LLM (parser local)"
        }
    }

    private var connectedTargets: Int {
        sync.targetStates.reduce(into: 0) { acc, kv in if kv.value.isUsable { acc += 1 } }
    }

    private var syncLabel: String {
        if sync.isSyncing { return "Sincronizando…" }
        if let last = sync.lastSync { return "Sincronizado \(Fmt.relative(last))" }
        return connectedTargets > 0
            ? "\(connectedTargets) destino(s) conectado(s)" : "Sem destinos conectados"
    }

    var body: some View {
        HStack(spacing: Theme.spacingM) {
            capsule(
                dot: transcription.progress.isActive ? .accentColor : .green,
                text: engineLabel,
                helpText: "Motor de transcrição em uso. Clique para abrir os Ajustes de Transcrição."
            ) { openSettings(.transcription) }

            capsule(
                dot: settings.settings.llmBackend == .none ? Color.secondary : .green,
                text: llmLabel,
                helpText: "Modelo de linguagem que interpreta as capturas. Clique para abrir os Ajustes de Inteligência."
            ) { openSettings(.intelligence) }

            Spacer(minLength: Theme.spacingS)

            capsule(
                dot: connectedTargets > 0 ? .green : Color.secondary,
                text: syncLabel,
                spinning: sync.isSyncing,
                helpText: "Estado da sincronização com calendários e lembretes. Clique para abrir as Integrações."
            ) { openSettings(.integrations) }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: sync.isSyncing)
        }
        .font(Theme.captionFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func openSettings(_ tab: SettingsTab) {
        env.selectedSettingsTab = tab
        env.selectedTab = .settings
    }

    /// Cápsula de indicador: ponto de status colorido (ou spinner mini quando
    /// há trabalho em andamento) + texto. Clicável, com hover e tooltip.
    private func capsule(dot: Color,
                         text: String,
                         spinning: Bool = false,
                         helpText: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                // Coluna fixa de 8pt: trocar ponto por spinner não desloca o texto.
                ZStack {
                    if spinning {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.55)
                    } else {
                        Circle().fill(dot)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(width: 8, height: 8)
                Text(text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, Theme.spacingS)
            .padding(.vertical, 3)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .hoverHighlight(radius: Theme.radiusPill)
        .help(helpText)
        .accessibilityLabel(text)
    }
}

// MARK: - Toast

private struct ToastOverlay: View {
    let toast: Toast?

    var body: some View {
        Group {
            if let toast {
                ToastView(toast: toast)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .id(toast.id)
            }
        }
        // Entrada com a spring de destaque — o toast é um evento, merece ênfase.
        .animation(Theme.Motion.ok(Theme.Motion.emphasized), value: toast?.id)
    }
}
