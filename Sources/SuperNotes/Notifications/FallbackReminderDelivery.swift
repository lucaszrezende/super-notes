import AppKit
import Foundation
import Combine

/// Entrega os lembretes por uma janela do próprio app quando o macOS recusa
/// notificações ao Super Notes.
///
/// Por que isso existe: `UNUserNotificationCenter` exige que o app seja assinado
/// com um Team Identifier. Uma build assinada ad-hoc — que é o que sai até haver
/// um Developer ID — recebe `UNErrorDomain Code=1` e NUNCA entrega notificação.
/// Sem esta alternativa, o lembrete simplesmente não chegaria, que é justamente
/// a única coisa que o app promete fazer.
///
/// Limite honesto: só funciona com o app aberto. Quem quiser alerta com o app
/// fechado precisa conectar o Calendário ou os Lembretes da Apple, cujos
/// alarmes são disparados pelo sistema e não dependem desta permissão. A
/// interface diz isso ao usuário em vez de deixá-lo descobrir sozinho.
@MainActor
final class FallbackReminderDelivery: ObservableObject {

    @Published private(set) var isActive = false

    private let store: NoteStore
    private let settings: SettingsStore
    private weak var scheduler: NotificationScheduler?

    private var timer: Timer?
    /// Chaves `<noteID>-<offset>` já alertadas, para não repetir o mesmo alerta.
    private var delivered = Set<String>()
    private var presenting = false
    /// Painéis na tela e seus handlers — precisam ficar vivos enquanto o
    /// usuário não responde.
    private var panels: [NSPanel] = []
    private var handlers: [NSObject] = []

    /// Ação escolhida no alerta, encaminhada para quem sabe aplicar (o mesmo
    /// caminho das ações da notificação do sistema).
    var onAction: ((UUID, String) -> Void)?

    init(store: NoteStore, settings: SettingsStore, scheduler: NotificationScheduler) {
        self.store = store
        self.settings = settings
        self.scheduler = scheduler
    }

    func start() {
        guard timer == nil else { return }
        isActive = true
        // 20 s é suficiente: um lembrete que atrasa alguns segundos não
        // atrapalha, e o custo de varrer algumas centenas de notas é irrisório.
        let t = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        t.tolerance = 5
        timer = t
        RunLoop.main.add(t, forMode: .common)
        tick()
        Log.info("entrega alternativa de lembretes ativa", category: "notify")
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isActive = false
    }

    /// Evita alertar retroativamente tudo que venceu enquanto o app estava
    /// fechado: na primeira varredura, o que já passou de 1 h é considerado
    /// visto. Sem isso, abrir o app depois de uma semana despejaria dezenas de
    /// alertas de uma vez.
    func primeAsSeen(olderThan cutoff: TimeInterval = 3600, now: Date = Date()) {
        for note in store.notes {
            guard let due = note.dueDate else { continue }
            for offset in offsets(for: note) {
                let fire = due.addingTimeInterval(-Double(offset) * 60)
                if now.timeIntervalSince(fire) > cutoff {
                    delivered.insert(Self.key(note.id, offset))
                }
            }
        }
    }

    // MARK: - Varredura

    private func tick() {
        guard settings.settings.notificationsEnabled else { return }
        // No máximo 4 painéis na tela: além disso vira poluição.
        guard panels.count < 4 else { return }
        let now = Date()
        guard !settings.isWithinQuietHours(now) else { return }

        for note in store.notes {
            guard note.status == .open, let due = note.dueDate else { continue }
            if let snoozed = note.snoozedUntil, snoozed > now { continue }

            for offset in offsets(for: note) {
                let key = Self.key(note.id, offset)
                guard !delivered.contains(key) else { continue }
                let fire = due.addingTimeInterval(-Double(offset) * 60)
                // Janela de 12 h: alerta o que venceu há pouco, mas não
                // ressuscita lembrete antigo depois de dias fechado.
                guard fire <= now, now.timeIntervalSince(fire) < 12 * 3600 else { continue }
                delivered.insert(key)
                present(note: note, offsetMinutes: offset, dueDate: due)
                return // um alerta por vez; o resto vem no próximo tick
            }
        }
    }

    private func offsets(for note: Note) -> [Int] {
        var list = note.alarmsMinutesBefore
        if !list.contains(0) { list.append(0) }
        return list.sorted(by: >)
    }

    private static func key(_ id: UUID, _ offset: Int) -> String { "\(id.uuidString)-\(offset)" }

    // MARK: - Alerta

    /// Painel flutuante NÃO-modal.
    ///
    /// `NSAlert.runModal()` seria mais curto, mas bloqueia a main thread: se o
    /// lembrete vence antes de a janela principal existir, o app trava com o
    /// alerta invisível e nenhuma janela abre. Um painel próprio também é o
    /// certo conceitualmente — o lembrete precisa aparecer com a janela
    /// principal fechada, que é como um app de barra de menus costuma ficar.
    private func present(note: Note, offsetMinutes: Int, dueDate: Date) {
        let width: CGFloat = 400
        let insets: CGFloat = 16
        let iconSize: CGFloat = 36
        // Largura útil dos textos ao lado do ícone (insets + ícone + gap).
        let textWidth = width - insets * 2 - iconSize - 12

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 100),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.title = "Super Notes"
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let content = NSStackView()
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: insets, left: insets, bottom: insets, right: insets)
        content.translatesAutoresizingMaskIntoConstraints = false

        // Cabeçalho: ícone do tipo num quadradinho colorido (mesma identidade
        // visual do KindIcon do app) + título e subtítulo.
        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let title = NSTextField(labelWithString: note.title.isEmpty ? "Lembrete" : note.title)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 2
        title.preferredMaxLayoutWidth = textWidth
        textStack.addArrangedSubview(title)

        var detail = offsetMinutes == 0
            ? "Agora · \(Fmt.time.string(from: dueDate))"
            : "Em \(offsetMinutes) min · \(Fmt.time.string(from: dueDate))"
        if let location = note.location, !location.isEmpty { detail += " · \(location)" }
        let subtitle = NSTextField(labelWithString: detail)
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        textStack.addArrangedSubview(subtitle)

        let header = NSStackView(views: [Self.kindBadge(for: note.kind, size: iconSize), textStack])
        header.orientation = .horizontal
        header.alignment = .top
        header.spacing = 12
        content.addArrangedSubview(header)

        if !note.body.isEmpty {
            let body = NSTextField(wrappingLabelWithString: String(note.body.prefix(220)))
            body.font = .systemFont(ofSize: 12)
            body.textColor = .labelColor
            body.preferredMaxLayoutWidth = width - insets * 2
            content.addArrangedSubview(body)
        }
        if !note.checklist.isEmpty {
            let items = note.checklist.prefix(6).map { "• \($0.text)" }.joined(separator: "\n")
            let list = NSTextField(wrappingLabelWithString: items)
            list.font = .systemFont(ofSize: 12)
            list.textColor = .secondaryLabelColor
            list.preferredMaxLayoutWidth = width - insets * 2
            content.addArrangedSubview(list)
        }

        let buttons = NSStackView()
        buttons.orientation = .horizontal
        buttons.spacing = 8

        // O closure precisa remover o próprio handler do array; a caixa
        // resolve a referência circular declaração-antes-de-usar.
        var handlerBox: PanelActionHandler?
        let handler = PanelActionHandler { [weak self] action in
            panel.close()
            self?.panels.removeAll { $0 === panel }
            if let h = handlerBox { self?.handlers.removeAll { $0 === h } }
            self?.onAction?(note.id, action)
        }
        handlerBox = handler
        // O handler morreria no fim do método; o array o mantém vivo.
        handlers.append(handler)

        for (label, action, prominent) in [
            ("Concluir", "DONE", true), ("Adiar 10 min", "SNOOZE_10", false), ("Abrir", "OPEN", false)
        ] {
            let b = NSButton(title: label, target: handler, action: #selector(PanelActionHandler.fire(_:)))
            b.identifier = NSUserInterfaceItemIdentifier(action)
            b.bezelStyle = .push // bezel moderno do macOS 14
            b.controlSize = .regular
            if prominent { b.keyEquivalent = "\r" } // ganha a cor de destaque
            buttons.addArrangedSubview(b)
        }
        content.addArrangedSubview(buttons)

        let container = NSView()
        container.identifier = NSUserInterfaceItemIdentifier("supernotes.reminder")
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            container.widthAnchor.constraint(equalToConstant: width)
        ])
        panel.contentView = container
        panel.setContentSize(container.fittingSize)

        // Empilha no canto superior direito, sem cobrir o painel anterior.
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            let offset = CGFloat(panels.count) * (panel.frame.height + 12)
            panel.setFrameOrigin(NSPoint(
                x: frame.maxX - panel.frame.width - 20,
                y: frame.maxY - panel.frame.height - 20 - offset
            ))
        }

        panels.append(panel)
        // Entrada com fade curto — chama atenção sem sobressalto. Nunca modal.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
        NSSound.beep()
        Log.info("lembrete entregue no app: \(note.title)", category: "notify")
    }

    /// Quadradinho colorido com o símbolo do tipo — espelho AppKit do
    /// `KindIcon` SwiftUI, para o mesmo tipo ter a mesma cara em todo lugar.
    private static func kindBadge(for kind: CaptureKind, size: CGFloat) -> NSView {
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.backgroundColor = nsAccent(for: kind).cgColor
        badge.layer?.cornerRadius = size * 0.3
        badge.layer?.cornerCurve = .continuous
        badge.translatesAutoresizingMaskIntoConstraints = false

        let config = NSImage.SymbolConfiguration(pointSize: size * 0.45, weight: .semibold)
        let symbol = NSImage(systemSymbolName: kind.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        let icon = NSImageView()
        icon.image = symbol
        icon.contentTintColor = .white
        icon.translatesAutoresizingMaskIntoConstraints = false
        badge.addSubview(icon)

        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: size),
            badge.heightAnchor.constraint(equalToConstant: size),
            icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
        ])
        return badge
    }

    /// Mesmas cores do `Theme.accent(for:)`, em NSColor (superfície AppKit).
    private static func nsAccent(for kind: CaptureKind) -> NSColor {
        switch kind {
        case .reminder: return .systemOrange
        case .task: return .systemBlue
        case .event: return .systemPurple
        case .note: return .systemGray
        case .idea: return .systemYellow
        case .list: return .systemTeal
        case .meeting: return .systemPink
        }
    }
}

/// Alvo das ações do painel. `NSButton` guarda `target` fracamente, então
/// alguém precisa manter o handler vivo — no caso, o array em
/// `FallbackReminderDelivery`.
private final class PanelActionHandler: NSObject {
    private let onFire: (String) -> Void
    init(onFire: @escaping (String) -> Void) { self.onFire = onFire }

    @objc func fire(_ sender: NSButton) {
        onFire(sender.identifier?.rawValue ?? "OPEN")
    }
}
