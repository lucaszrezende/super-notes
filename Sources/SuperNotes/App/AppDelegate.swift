import AppKit
import Combine
import Foundation
import ServiceManagement
import SwiftUI
import UserNotifications

// MARK: - Instância única do AppEnvironment

/// Guarda o único `AppEnvironment` do processo. É criado sob demanda para que o
/// modo `--self-test` consiga encerrar antes de tocar em qualquer serviço, e
/// para que cena SwiftUI e `AppDelegate` compartilhem o mesmo objeto seja qual
/// for a ordem em que a runtime os inicializa.
@MainActor
enum AppEnvironmentProvider {
    private static var instance: AppEnvironment?

    static var shared: AppEnvironment {
        if let instance { return instance }
        let created = AppEnvironment()
        instance = created
        return created
    }

    /// Sem efeito colateral — usado no encerramento, quando criar o ambiente do
    /// zero só faria trabalho inútil.
    static var existing: AppEnvironment? { instance }
}

// MARK: - Delegate

/// Cuida de tudo que é AppKit: modo self-test, política de ativação (dock),
/// abertura no login, ações das notificações, overlay de captura e o
/// encerramento limpo. Nenhum caminho aqui exige permissão concedida: sem
/// microfone, sem calendário e sem notificações o app sobe normalmente e a UI
/// mostra o que falta configurar.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    private var env: AppEnvironment?
    private var cancellables = Set<AnyCancellable>()
    private var notificationObservers: [NSObjectProtocol] = []

    // Últimos valores efetivamente aplicados. O SettingsStore publica a cada
    // tecla digitada nos Ajustes; sem isso registraríamos o login item e
    // reinstalaríamos os atalhos dezenas de vezes por segundo.
    private var appliedActivationPolicy: NSApplication.ActivationPolicy?
    private var appliedLaunchAtLogin: Bool?
    private var appliedHotkeySignature: String?

    // MARK: Ciclo de vida

    func applicationWillFinishLaunching(_ notification: Notification) {
        // `--self-test` precisa rodar e sair ANTES de qualquer janela existir:
        // o Makefile o executa direto do binário SwiftPM, sem bundle.
        // Um app de captura rápida não deve participar da restauração de
        // janelas do macOS: se ele morrer uma vez, o usuário passa a ver para
        // sempre o alerta "foi encerrado durante a reabertura das janelas",
        // que bloqueia a interface e não explica nada de útil.
        UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])

        if CommandLine.arguments.contains("--self-test") {
            let failures = SelfTest.run()
            exit(Int32(clamping: max(0, min(failures, 125))))
        }

        // Modos de diagnóstico (--transcribe/--extract/--pipeline/--doctor)
        // exercitam o pipeline real sem UI. Saem sozinhos quando terminam.
        if DebugCLI.handleIfRequested() { return }

        let environment = AppEnvironmentProvider.shared
        env = environment

        // A política de ativação tem que valer antes da primeira janela, senão
        // o ícone do dock pisca ao iniciar com `hideDockIcon` ligado.
        applyActivationPolicy(for: environment.settingsStore.settings)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let environment = env ?? AppEnvironmentProvider.shared
        env = environment

        wireNotificationActions(environment)
        wireCaptureOverlay(environment)
        wireSettingsObservation(environment)
        wireAppNotifications()

        // Bootstrap é assíncrono e tolerante a falhas: nada aqui bloqueia a UI
        // nem depende de permissão concedida.
        Task { @MainActor in
            await environment.bootstrap()
            // Depois do bootstrap e fora de qualquer atualização de view:
            // a primeira execução abre o assistente de configuração.
            environment.presentOnboardingIfNeeded()

            // Suporte de verificação visual: `--tab agenda` abre numa aba
            // específica e `--select-first` seleciona a primeira nota. Usado
            // pelos testes de screenshot; inofensivo em uso normal.
            if let idx = CommandLine.arguments.firstIndex(of: "--tab"),
               idx + 1 < CommandLine.arguments.count,
               let tab = MainTab(rawValue: CommandLine.arguments[idx + 1]) {
                environment.selectedTab = tab
            }
            // Canal de verificação visual: permite trocar de aba/consulta em
            // runtime sem Acessibilidade (testes de screenshot). Atrás de flag
            // porque DistributedNotificationCenter é visível a qualquer
            // processo local — sem a flag, os observers nem existem.
            if CommandLine.arguments.contains("--ui-test") {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.supernotes.debug.tab"),
                object: nil, queue: .main
            ) { note in
                guard let raw = note.object as? String, let tab = MainTab(rawValue: raw) else { return }
                Task { @MainActor in AppEnvironmentProvider.shared.selectedTab = tab }
            }
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.supernotes.debug.query"),
                object: nil, queue: .main
            ) { note in
                guard let q = note.object as? String else { return }
                Task { @MainActor in
                    NotificationCenter.default.post(
                        name: Notification.Name("com.supernotes.debug.query.local"), object: q)
                }
            }
            }

            if CommandLine.arguments.contains("--select-first") {
                environment.selectedNoteID = environment.noteStore.inbox().first?.id
                    ?? environment.noteStore.notes.first?.id
            }
            self.applySettings(environment.settingsStore.settings, environment: environment)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let environment = AppEnvironmentProvider.existing else { return }
        environment.digest.stop()
        environment.hotkeys.unregisterAll()
        environment.capture.cancel()
        CaptureOverlayWindow.shared.hide()
        environment.noteStore.saveNow()
        environment.settingsStore.saveNow()
        cancellables.removeAll()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
        Log.info("encerrando — dados salvos", category: "app")
    }

    /// Clique no ícone do dock com a janela fechada.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { MainWindowOpener.open() }
        return true
    }

    /// Fechar a janela não encerra o app: ele continua vivo na barra de menus
    /// esperando o atalho global.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    // MARK: Ligações

    private func wireAppNotifications() {
        let center = NotificationCenter.default

        // Complementa o observador da própria janela: quando ela está fechada,
        // não existe view viva para reagir.
        notificationObservers.append(
            center.addObserver(forName: .superNotesOpenMainWindow, object: nil, queue: .main) { _ in
                Task { @MainActor in MainWindowOpener.open() }
            }
        )
        notificationObservers.append(
            center.addObserver(forName: .superNotesOpenSettings, object: nil, queue: .main) { _ in
                Task { @MainActor in MainWindowOpener.openSettings() }
            }
        )
    }

    /// Espelha o estado do `CaptureController` na HUD flutuante.
    private func wireCaptureOverlay(_ environment: AppEnvironment) {
        environment.capture.$state
            .removeDuplicates()
            .sink { state in
                Task { @MainActor in
                    CaptureOverlayWindow.shared.updateVisibility(for: state, env: environment)
                }
            }
            .store(in: &cancellables)
    }

    private func wireSettingsObservation(_ environment: AppEnvironment) {
        environment.settingsStore.$settings
            .removeDuplicates()
            .sink { [weak self] settings in
                Task { @MainActor in
                    self?.applySettings(settings, environment: environment)
                }
            }
            .store(in: &cancellables)
    }

    private func applySettings(_ settings: Settings, environment: AppEnvironment) {
        applyActivationPolicy(for: settings)
        applyLaunchAtLogin(settings.launchAtLogin, environment: environment)
        applyHotkeys(settings, environment: environment)
    }

    // MARK: Dock

    private func applyActivationPolicy(for settings: Settings) {
        // Esconder o dock sem ícone na barra de menus deixaria o app
        // inalcançável — nesse caso o dock ganha.
        let hide = settings.hideDockIcon && settings.showMenuBarIcon
        let policy: NSApplication.ActivationPolicy = hide ? .accessory : .regular
        guard appliedActivationPolicy != policy else { return }
        appliedActivationPolicy = policy

        guard NSApp.activationPolicy() != policy else { return }
        if !NSApp.setActivationPolicy(policy) {
            Log.warn("não foi possível mudar a política de ativação para \(policy.rawValue)", category: "app")
            appliedActivationPolicy = NSApp.activationPolicy()
            return
        }
        // Voltar para `.regular` sem reativar deixa o app sem menu.
        if policy == .regular {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    // MARK: Abrir no login

    private func applyLaunchAtLogin(_ enabled: Bool, environment: AppEnvironment) {
        guard appliedLaunchAtLogin != enabled else { return }
        appliedLaunchAtLogin = enabled

        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
            } else {
                if service.status == .enabled { try service.unregister() }
            }
            Log.info("abrir no login: \(enabled ? "ativado" : "desativado")", category: "app")
        } catch {
            Log.error(error, context: "SMAppService.mainApp", category: "app")
            environment.show(Toast(
                kind: .error,
                title: enabled
                    ? "Não foi possível ativar a abertura no login"
                    : "Não foi possível desativar a abertura no login",
                message: "Isso exige o Super Notes.app instalado em /Applications e assinado."
            ))
            // Reflete a realidade nos Ajustes em vez de mentir para o usuário.
            if enabled {
                environment.settingsStore.settings.launchAtLogin = false
            }
        }
    }

    // MARK: Atalhos globais

    /// Reinstala o atalho global apenas quando algum campo relevante mudou.
    private func applyHotkeys(_ settings: Settings, environment: AppEnvironment) {
        let signature = [
            String(settings.hotkeyEnabled),
            String(settings.hotkeyKeyCode),
            String(settings.hotkeyModifiers),
            settings.hotkeyMode.rawValue,
            String(settings.textCaptureEnabled),
            String(settings.textCaptureKeyCode),
            String(settings.textCaptureModifiers)
        ].joined(separator: "|")

        guard appliedHotkeySignature != signature else { return }
        let isFirstApplication = appliedHotkeySignature == nil
        appliedHotkeySignature = signature
        // No primeiro passe o `bootstrap()` já instalou; evita registrar duas vezes.
        guard !isFirstApplication else { return }
        environment.installHotkeys()
    }

    // MARK: Ações das notificações

    private func wireNotificationActions(_ environment: AppEnvironment) {
        environment.notifications.onAction = { [weak self] noteID, actionID in
            Task { @MainActor in
                self?.handleNotificationAction(noteID: noteID, actionID: actionID, environment: environment)
            }
        }
    }

    private func handleNotificationAction(noteID: UUID, actionID: String, environment: AppEnvironment) {
        switch actionID {
        case "DONE":
            complete(noteID: noteID, environment: environment)
        case "SNOOZE_10":
            snooze(noteID: noteID, until: Date().addingTimeInterval(10 * 60), environment: environment)
        case "SNOOZE_60":
            snooze(noteID: noteID, until: Date().addingTimeInterval(60 * 60), environment: environment)
        case "SNOOZE_TOMORROW":
            snooze(noteID: noteID, until: tomorrowMorning(environment.settingsStore.settings), environment: environment)
        case "OPEN", UNNotificationDefaultActionIdentifier:
            openNote(noteID, environment: environment)
        case UNNotificationDismissActionIdentifier:
            break
        default:
            Log.warn("ação de notificação desconhecida: \(actionID)", category: "notifications")
            openNote(noteID, environment: environment)
        }
    }

    private func complete(noteID: UUID, environment: AppEnvironment) {
        guard environment.noteStore.note(id: noteID) != nil else {
            Log.warn("ação DONE para nota inexistente \(noteID)", category: "notifications")
            return
        }
        environment.noteStore.setStatus(.done, for: noteID)
        environment.notifications.cancel(for: noteID)
        // Ressincroniza para que o item também suma do Calendário/Lembretes.
        if let updated = environment.noteStore.note(id: noteID) {
            environment.show(.success(L10n.t("status.done"), updated.title))
            Task { @MainActor in await environment.sync.updateEverywhere(updated) }
        }
    }

    private func snooze(noteID: UUID, until date: Date, environment: AppEnvironment) {
        guard environment.noteStore.note(id: noteID) != nil else {
            Log.warn("ação SNOOZE para nota inexistente \(noteID)", category: "notifications")
            return
        }
        environment.noteStore.snooze(id: noteID, until: date)
        environment.notifications.cancel(for: noteID)
        guard let updated = environment.noteStore.note(id: noteID) else { return }
        environment.show(.info(L10n.t("status.snoozed"), Fmt.full.string(from: date)))
        Task { @MainActor in
            await environment.notifications.schedule(for: updated)
            await environment.sync.updateEverywhere(updated)
        }
    }

    private func openNote(_ noteID: UUID, environment: AppEnvironment) {
        environment.selectedNoteID = noteID
        // A aba de notas mostra qualquer status; a Entrada só mostra abertas.
        environment.openMainWindow(tab: .notes)
    }

    /// Amanhã no horário padrão dos Ajustes. Sem force-unwrap: se o calendário
    /// recusar a data (mudança de fuso), cai em +24 h.
    private func tomorrowMorning(_ settings: Settings) -> Date {
        let now = Date()
        let calendar = Calendar.current
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
              let target = calendar.date(
                bySettingHour: min(max(settings.defaultTimeOfDayHour, 0), 23),
                minute: min(max(settings.defaultTimeOfDayMinute, 0), 59),
                second: 0,
                of: tomorrow
              )
        else {
            return now.addingTimeInterval(24 * 60 * 60)
        }
        return target
    }
}
