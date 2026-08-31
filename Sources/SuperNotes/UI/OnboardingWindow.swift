import AppKit
import SwiftUI

/// Apresenta a introdução numa NSWindow própria em vez de `.sheet`.
///
/// Por quê: uma folha anexada à raiz de um `WindowGroup` não aparece de forma
/// confiável no macOS. O conteúdo chega a ser construído (o `onAppear` dispara)
/// mas a folha nunca é exibida — provavelmente por anexar a uma NSWindow que
/// ainda não é a janela real da cena. Adiar a apresentação não resolveu.
/// Uma janela AppKit criada explicitamente é determinística, e para um
/// assistente de primeira execução também é melhor UX: tem título, é
/// redimensionável e não bloqueia a janela principal.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    static let shared = OnboardingWindowController()

    private var window: NSWindow?
    private weak var env: AppEnvironment?

    var isVisible: Bool { window?.isVisible ?? false }

    func show(env: AppEnvironment) {
        self.env = env

        if let window {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        // Tamanhos acompanham o layout novo da OnboardingView (hero centrado
        // + passo final de resumo pedem um pouco mais de altura).
        let root = OnboardingView()
            .environmentObject(env)
            .frame(minWidth: 620, minHeight: 560)

        let hosting = NSHostingController(rootView: root)
        let win = NSWindow(contentViewController: hosting)
        win.title = "Bem-vindo ao Super Notes"
        win.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        win.setContentSize(NSSize(width: 680, height: 640))
        win.minSize = NSSize(width: 620, height: 560)
        win.isReleasedWhenClosed = false
        win.center()
        win.delegate = self
        // Acima da janela principal sem ser modal: o usuário pode explorar o
        // app enquanto configura, e fechar quando quiser.
        win.level = .normal
        win.collectionBehavior = [.fullScreenAuxiliary]

        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Log.info("introdução apresentada", category: "onboarding")
    }

    func close() {
        window?.close()
        window = nil
    }

    /// Fechar pelo X equivale a "pular por enquanto": não marca como concluído,
    /// então a introdução volta no próximo lançamento até o usuário terminá-la
    /// ou pular explicitamente pelo botão.
    func windowWillClose(_ notification: Notification) {
        env?.showOnboarding = false
        window = nil
    }
}
