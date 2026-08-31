import AppKit
import SwiftUI

// MARK: - Ponto de entrada

/// Shell do app: cenas, menus e o roteamento de "abrir a janela principal".
/// Toda a lógica de ciclo de vida (permissões, atalhos, notificações) vive no
/// `AppDelegate` — aqui só ficam as cenas SwiftUI e os comandos de menu.
@main
struct SuperNotesApp: App {

    /// Identificador da cena principal. Usado pelo `MainWindowOpener` para
    /// recriar a janela depois que o usuário a fecha.
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    /// O mesmo objeto que o `AppDelegate` usa — o provider garante instância
    /// única independente de quem chegar primeiro (cena ou delegate).
    @StateObject private var env = AppEnvironmentProvider.shared

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            RootWindowView()
                .environmentObject(env)
        }
        .defaultSize(width: 1100, height: 720)
        .windowToolbarStyle(.unified)
        .commands { SuperNotesCommands(env: env) }

        // `isInserted` permite ligar/desligar o ícone da barra de menus sem
        // recriar a cena — o AppEnvironment republica mudanças dos Ajustes.
        MenuBarExtra(
            "Super Notes",
            systemImage: "waveform.circle.fill",
            isInserted: menuBarIconBinding
        ) {
            MenuBarView()
                .environmentObject(env)
        }
        .menuBarExtraStyle(.window)

        // Qualificado: `Settings` sem módulo resolveria para o struct de
        // configuração do contrato, não para a cena da SwiftUI.
        SwiftUI.Settings {
            SettingsView()
                .environmentObject(env)
                .frame(minWidth: 660, minHeight: 480)
        }
    }

    private var menuBarIconBinding: Binding<Bool> {
        Binding(
            get: { env.settingsStore.settings.showMenuBarIcon },
            set: { newValue in
                // O MenuBarExtra reescreve este binding a cada atualização de
                // cena, com o MESMO valor. Sem o guard, cada escrita dispara o
                // objectWillChange do SettingsStore, que o AppEnvironment
                // republica, que reavalia a cena, que escreve de novo: laço
                // infinito que estoura a pilha (EXC_BAD_ACCESS no guard de
                // stack). O setter precisa ser idempotente.
                guard newValue != env.settingsStore.settings.showMenuBarIcon else { return }
                // Nunca deixe o usuário sem nenhum ponto de acesso ao app.
                if !newValue && env.settingsStore.settings.hideDockIcon {
                    env.settingsStore.settings.hideDockIcon = false
                }
                env.settingsStore.settings.showMenuBarIcon = newValue
            }
        )
    }
}

// MARK: - Conteúdo da janela principal

/// Envelopa a `MainWindowView` com o que é responsabilidade do shell: tamanho
/// mínimo, folha de onboarding e o registro da ação de reabrir a janela.
private struct RootWindowView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openWindow) private var openWindow

    private var onboardingBinding: Binding<Bool> {
        Binding(
            get: { env.showOnboarding },
            // Mesma armadilha do menuBarIconBinding: escrever o mesmo valor
            // realimenta o objectWillChange e reavalia a cena sem parar.
            set: { newValue in
                guard newValue != env.showOnboarding else { return }
                env.showOnboarding = newValue
            }
        )
    }

    var body: some View {
        MainWindowView()
            .frame(minWidth: 900, minHeight: 600)
            .sheet(isPresented: onboardingBinding) {
                OnboardingView()
                    .environmentObject(env)
            }
            .onAppear {
                env.presentOnboardingIfNeeded()
                // Só a SwiftUI sabe recriar uma janela de WindowGroup fechada;
                // guardamos a ação para o AppKit (dock, notificações) usar.
                MainWindowOpener.register { openWindow(id: SuperNotesApp.mainWindowID) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .superNotesOpenMainWindow)) { _ in
                MainWindowOpener.open()
            }
    }
}

// MARK: - Abertura da janela principal

/// Ponte entre o AppKit e a ação SwiftUI `openWindow`. Necessária porque
/// notificações, o ícone do dock e a barra de menus precisam trazer a janela de
/// volta mesmo depois de ela ter sido fechada.
@MainActor
enum MainWindowOpener {

    private static var openAction: (@MainActor () -> Void)?

    static func register(_ action: @escaping @MainActor () -> Void) {
        openAction = action
    }

    /// Ativa o app e traz (ou recria) a janela principal.
    static func open() {
        NSApp.activate(ignoringOtherApps: true)

        if let action = openAction {
            action()
            return
        }
        if let window = existingMainWindow() {
            window.makeKeyAndOrderFront(nil)
            return
        }
        // Caminho degradado: nenhuma cena SwiftUI chegou a renderizar ainda —
        // desminiaturiza qualquer janela normal que exista.
        var restored = false
        for window in NSApp.windows where !(window is NSPanel) && window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
            restored = true
        }
        if !restored {
            Log.warn("nenhuma janela principal disponível para abrir", category: "app")
        }
    }

    /// Abre a cena de Ajustes. O seletor mudou de nome no macOS 13; tentamos os
    /// dois para não depender de uma versão específica.
    static func openSettings() {
        NSApp.activate(ignoringOtherApps: true)
        let selectors = [Selector(("showSettingsWindow:")), Selector(("showPreferencesWindow:"))]
        for selector in selectors where NSApp.sendAction(selector, to: nil, from: nil) {
            return
        }
        Log.warn("não foi possível abrir a cena de Ajustes", category: "app")
    }

    private static func existingMainWindow() -> NSWindow? {
        NSApp.windows.first { window in
            guard !(window is NSPanel) else { return false }
            guard let identifier = window.identifier?.rawValue else { return false }
            return identifier.hasPrefix(SuperNotesApp.mainWindowID)
        }
    }
}

// MARK: - Comandos de menu

/// Textos de menu que não existem no `L10n` do contrato. Escolhe o idioma sem
/// inventar chaves novas na tabela compartilhada.
private func menuText(_ pt: String, _ en: String) -> String {
    L10n.current == "pt" ? pt : en
}

private struct SuperNotesCommands: Commands {
    let env: AppEnvironment

    var body: some Commands {
        // Substitui "Nova janela" — em um app de janela única o ⌘N útil é o de
        // captura.
        CommandGroup(replacing: .newItem) {
            Button(L10n.t("menu.newCapture")) {
                Task { @MainActor in await env.capture.beginVoiceCapture() }
            }
            .keyboardShortcut("n", modifiers: .command)

            Button(meetingCommandTitle) {
                Task { @MainActor in
                    if env.capture.isMeetingMode {
                        await env.capture.stopMeeting()
                    } else {
                        await env.capture.startMeeting()
                    }
                }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])

            Button(menuText("Capturar texto selecionado", "Capture selected text")) {
                Task { @MainActor in await env.capture.captureSelectedText() }
            }
            .keyboardShortcut("v", modifiers: [.command, .shift, .option])

            Divider()

            Button(L10n.t("menu.open")) {
                MainWindowOpener.open()
            }
            .keyboardShortcut("0", modifiers: .command)
        }

        // Mantém ⌘, no lugar canônico do menu do app, apontando para a cena
        // `Settings` (o `SettingsLink` faz isso sem seletor privado).
        CommandGroup(replacing: .appSettings) {
            SettingsLink {
                Text(L10n.t("menu.settings"))
            }
            .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu(menuText("Notas", "Notes")) {
            Button(menuText("Sincronizar agora", "Sync now")) {
                Task { @MainActor in
                    await env.sync.refreshStates()
                    await env.sync.syncAllPending()
                }
            }
            .keyboardShortcut("r", modifiers: .command)

            Button(menuText("Resumo do dia", "Daily digest")) {
                Task { @MainActor in
                    let text = await env.digest.generateNow()
                    // Mostra sempre alguma confirmação: um menu que parece não
                    // fazer nada é pior do que um resumo vazio.
                    let firstLine = text
                        .split(separator: "\n", omittingEmptySubsequences: true)
                        .first
                        .map(String.init)
                    env.show(.info(
                        L10n.t("digest.title"),
                        firstLine ?? menuText("Nada para hoje.", "Nothing for today.")
                    ))
                }
            }

            Divider()

            ForEach(MainTab.allCases) { tab in
                Button(tab.title) {
                    env.openMainWindow(tab: tab)
                }
            }
        }

        CommandGroup(replacing: .help) {
            Button(menuText("Ajuda do Super Notes", "Super Notes Help")) {
                openExternal(AppInfo.siteURL)
            }
            Button(menuText("Repositório no GitHub", "GitHub repository")) {
                openExternal(AppInfo.repoURL)
            }
            Divider()
            Button(menuText("Abrir pasta de dados", "Open data folder")) {
                NSWorkspace.shared.open(Paths.support)
            }
            Button(menuText("Abrir log de diagnóstico", "Open diagnostics log")) {
                let file = Log.logFile
                if FileManager.default.fileExists(atPath: file.path) {
                    NSWorkspace.shared.open(file)
                } else {
                    NSWorkspace.shared.open(Paths.logs)
                }
            }
        }
    }

    private var meetingCommandTitle: String {
        env.capture.isMeetingMode
            ? menuText("Encerrar modo reunião", "End meeting mode")
            : menuText("Modo reunião", "Meeting mode")
    }

    /// Abre um link externo sem force-unwrap; um endereço inválido só vira log.
    private func openExternal(_ raw: String) {
        guard let url = URL(string: raw) else {
            Log.error("URL inválida no menu de ajuda: \(raw)", category: "app")
            return
        }
        NSWorkspace.shared.open(url)
    }
}
