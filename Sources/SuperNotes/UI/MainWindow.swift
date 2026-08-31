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
                .navigationSplitViewColumnWidth(min: 176, ideal: 208, max: 300)
        } detail: {
            MainDetailPane(searchQuery: $searchQuery)
        }
        .frame(minWidth: 900, minHeight: 560)
        .overlay(alignment: .bottomTrailing) {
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

    @ViewBuilder
    private func row(for tab: MainTab) -> some View {
        if tab == .inbox && inboxCount > 0 {
            Label(tab.title, systemImage: tab.symbolName)
                .badge(inboxCount)
        } else {
            Label(tab.title, systemImage: tab.symbolName)
        }
    }

    private var captureButton: some View {
        VStack(spacing: 0) {
            Divider()
            Button {
                Task { @MainActor in await env.capture.beginVoiceCapture() }
            } label: {
                Label(L10n.t("menu.newCapture"), systemImage: "mic.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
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
                .accessibilityLabel("Limpar busca")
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
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, Theme.spacingS)
    }
}

// MARK: - Barra de status

private struct StatusBarView: View {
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

    private var syncLabel: String {
        if sync.isSyncing { return "Sincronizando…" }
        if let last = sync.lastSync { return "Sincronizado \(Fmt.relative(last))" }
        let connected = sync.targetStates.filter { $0.value.isUsable }.count
        return connected > 0 ? "\(connected) destino(s) conectado(s)" : "Sem destinos conectados"
    }

    private var syncSymbol: String {
        if sync.isSyncing { return "arrow.triangle.2.circlepath" }
        return sync.targetStates.contains(where: { $0.value.isUsable })
            ? "checkmark.icloud" : "icloud.slash"
    }

    var body: some View {
        HStack(spacing: Theme.spacingL) {
            item(symbol: "waveform", text: engineLabel, tint: transcription.progress.isActive ? .accentColor : .secondary)
            item(symbol: "brain", text: llmLabel, tint: settings.settings.llmBackend == .none ? .secondary : .accentColor)
            Spacer(minLength: Theme.spacingS)
            item(symbol: syncSymbol, text: syncLabel, tint: sync.isSyncing ? .accentColor : .secondary)
        }
        .font(Theme.captionFont)
        .foregroundStyle(.secondary)
        .padding(.horizontal, Theme.spacingM)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    private func item(symbol: String, text: String, tint: Color) -> some View {
        HStack(spacing: Theme.spacingXS) {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(text).lineLimit(1).truncationMode(.middle)
        }
        .help(text)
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
        .animation(.easeInOut(duration: 0.2), value: toast?.id)
    }
}
