import SwiftUI

/// Tokens visuais do app. Tudo referencia cores semânticas do sistema para
/// funcionar em claro e escuro sem trabalho extra.
enum Theme {
    // Espaçamento
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 8
    static let spacingM: CGFloat = 12
    static let spacingL: CGFloat = 20
    static let spacingXL: CGFloat = 32

    // Raios
    static let radiusS: CGFloat = 6
    static let radiusM: CGFloat = 10
    static let radiusL: CGFloat = 16
    static let radiusPill: CGFloat = 999

    // Cores de acento por tipo de captura
    static func accent(for kind: CaptureKind) -> Color {
        switch kind {
        case .reminder: return .orange
        case .task: return .blue
        case .event: return .purple
        case .note: return .gray
        case .idea: return .yellow
        case .list: return .teal
        case .meeting: return .pink
        }
    }

    static func color(for priority: Priority) -> Color {
        switch priority {
        case .urgent: return .red
        case .high: return .orange
        case .normal: return .secondary
        case .low, .none: return .secondary.opacity(0.6)
        }
    }

    static func color(for status: NoteStatus) -> Color {
        switch status {
        case .open: return .primary
        case .done: return .green
        case .snoozed: return .orange
        case .archived, .cancelled: return .secondary
        }
    }

    // Tipografia
    static let titleFont = Font.system(size: 15, weight: .semibold, design: .rounded)
    static let bodyFont = Font.system(size: 13, weight: .regular)
    static let captionFont = Font.system(size: 11, weight: .medium)
    static let hudFont = Font.system(size: 16, weight: .medium, design: .rounded)

    // Dimensões da HUD de captura
    static let hudWidth: CGFloat = 460
    static let hudMinHeight: CGFloat = 120
}

/// Formatadores compartilhados (criar DateFormatter é caro — nunca dentro de body).
enum Fmt {
    nonisolated(unsafe) static let time: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .none; f.timeStyle = .short; return f
    }()
    nonisolated(unsafe) static let dayMonth: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("d MMM"); return f
    }()
    nonisolated(unsafe) static let full: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()
    nonisolated(unsafe) static let weekdayLong: DateFormatter = {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEEE d MMMM"); return f
    }()
    nonisolated(unsafe) static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    /// "em 2 h", "amanhã 15:00", "ontem" — relativo e curto para listas.
    static func relative(_ date: Date, from now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return time.string(from: date) }
        if cal.isDateInTomorrow(date) { return "amanhã \(time.string(from: date))" }
        if cal.isDateInYesterday(date) { return "ontem \(time.string(from: date))" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: date)).day ?? 0
        if days > 0 && days < 7 { return "\(weekdayLong.string(from: date))" }
        return full.string(from: date)
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = Int(max(0, seconds))
        return s < 60 ? "\(s)s" : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func bytes(_ count: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: count)
    }
}

// MARK: - Motion (vocabulário único de animação do app)
//
// Toda animação do app sai daqui. Três durações, duas springs — nada além.
// Um app parece "fluido" quando TODAS as transições respiram no mesmo ritmo;
// cada view inventando sua curva é o que produz a sensação de colcha de
// retalhos. `Motion.ok(_:)` respeita "Reduzir movimento" da Acessibilidade.
extension Theme {
    enum Motion {
        /// Hover, pressed, micro-feedback. Rápido o bastante para parecer físico.
        static let quick = Animation.easeOut(duration: 0.14)
        /// Transições de conteúdo (troca de estado, aparecer/sumir de linhas).
        static let standard = Animation.spring(response: 0.32, dampingFraction: 0.86)
        /// Entradas de destaque (HUD, painéis, onboarding).
        static let emphasized = Animation.spring(response: 0.42, dampingFraction: 0.8)

        /// Devolve a animação, ou nil quando o usuário pediu menos movimento.
        static func ok(_ animation: Animation) -> Animation? {
            NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : animation
        }
    }

    /// Sombras em dois níveis — mais que isso vira competição de elevação.
    enum Elevation {
        static let card = (color: Color.black.opacity(0.10), radius: CGFloat(8), y: CGFloat(2))
        static let floating = (color: Color.black.opacity(0.22), radius: CGFloat(24), y: CGFloat(8))
    }

    /// Gradiente da marca (o mesmo do ícone). Usado com MUITA parcimônia:
    /// hero do onboarding, botão primário de captura, e nada mais.
    static var brandGradient: LinearGradient {
        LinearGradient(
            colors: [Color(red: 0.36, green: 0.31, blue: 0.94),
                     Color(red: 0.62, green: 0.27, blue: 0.92)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
    }
}

// MARK: - Estilos compartilhados

/// Realce de hover para linhas e células. macOS é um ambiente de mouse:
/// TODA superfície clicável precisa responder ao cursor, senão parece morta.
struct HoverHighlight: ViewModifier {
    var radius: CGFloat = Theme.radiusM
    var padding: CGFloat = 0
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.06 : 0))
            )
            .onHover { inside in
                withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
            }
    }
}

/// Botão que encolhe levemente ao pressionar — feedback físico imediato.
struct PressableButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.965 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(Theme.Motion.ok(Theme.Motion.quick), value: configuration.isPressed)
    }
}

/// Fundo de cartão padrão: superfície levemente elevada, borda hairline.
struct CardBackground: ViewModifier {
    var radius: CGFloat = Theme.radiusL
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 1)
            )
    }
}

extension View {
    /// Realce ao passar o mouse. Use em toda linha/célula clicável.
    func hoverHighlight(radius: CGFloat = Theme.radiusM, padding: CGFloat = 0) -> some View {
        modifier(HoverHighlight(radius: radius, padding: padding))
    }
    /// Superfície de cartão padrão do app.
    func cardBackground(radius: CGFloat = Theme.radiusL) -> some View {
        modifier(CardBackground(radius: radius))
    }
    /// Transição padrão para conteúdo que aparece/some.
    func standardTransition() -> some View {
        transition(.opacity.combined(with: .scale(scale: 0.98)))
    }
}

/// Ícone do tipo de nota num quadrado arredondado colorido — a âncora visual
/// de identidade em listas, agenda e detalhe. Um só componente para o app
/// inteiro, para o mesmo tipo ter SEMPRE a mesma cara.
struct KindIcon: View {
    let kind: CaptureKind
    var size: CGFloat = 28

    var body: some View {
        Image(systemName: kind.symbolName)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
                    .fill(Theme.accent(for: kind).gradient)
            )
            .accessibilityHidden(true)
    }
}
