import SwiftUI
import AppKit

// Componentes reutilizáveis de UI. Tudo aqui é usado por várias telas
// (Ajustes, Onboarding, HUD de captura, listas) — por isso os inits têm
// defaults generosos e nada depende do AppEnvironment.

// MARK: - Helpers locais (fileprivate para não colidir com outros arquivos)

/// Nome em português de cada tipo de captura. Fica local porque `CaptureKind`
/// é do contrato e não pode ganhar extensões públicas aqui.
fileprivate func kindLabel(_ kind: CaptureKind) -> String {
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

fileprivate enum Surface {
    static var card: Color { Color(nsColor: .controlBackgroundColor) }
    static var stroke: Color { Color(nsColor: .separatorColor) }
    static var subtle: Color { Color(nsColor: .windowBackgroundColor) }
}

// MARK: - SectionCard

/// Bloco visual com título opcional e conteúdo empilhado. É a unidade de
/// composição de toda a tela de Ajustes.
struct SectionCard<Content: View>: View {
    private let title: String?
    private let subtitle: String?
    private let systemImage: String?
    private let accent: Color
    private let content: Content

    init(
        _ title: String? = nil,
        subtitle: String? = nil,
        systemImage: String? = nil,
        accent: Color = .accentColor,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.accent = accent
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.spacingM) {
            if title != nil || subtitle != nil {
                HStack(alignment: .center, spacing: Theme.spacingM) {
                    if let systemImage {
                        // Ícone num quadradinho tingido — âncora visual da seção,
                        // no mesmo desenho do KindIcon para o app falar uma língua só.
                        Image(systemName: systemImage)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accent)
                            .frame(width: 26, height: 26)
                            .background(
                                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                                    .fill(accent.opacity(0.14))
                            )
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if let title {
                            Text(title)
                                .font(Theme.titleFont)
                                .accessibilityAddTraits(.isHeader)
                        }
                        if let subtitle {
                            Text(subtitle)
                                .font(Theme.captionFont)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            content
        }
        .padding(Theme.spacingL)
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardBackground(radius: Theme.radiusL)
    }
}

// MARK: - SettingRow

/// Linha de ajuste: rótulo + descrição à esquerda, controle à direita.
/// `vertical` empilha o controle abaixo (útil para campos de texto largos).
struct SettingRow<Control: View>: View {
    private let label: String
    private let description: String?
    private let systemImage: String?
    private let vertical: Bool
    private let control: Control

    init(
        _ label: String,
        description: String? = nil,
        systemImage: String? = nil,
        vertical: Bool = false,
        @ViewBuilder control: () -> Control
    ) {
        self.label = label
        self.description = description
        self.systemImage = systemImage
        self.vertical = vertical
        self.control = control()
    }

    var body: some View {
        Group {
            if vertical {
                VStack(alignment: .leading, spacing: Theme.spacingS) {
                    labelStack
                    control
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Theme.spacingL) {
                    labelStack
                    Spacer(minLength: Theme.spacingM)
                    control
                        .layoutPriority(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Hover sutil: ajuda o olho a seguir a linha em cartões densos.
        .hoverHighlight(radius: Theme.radiusS, padding: Theme.spacingXS)
    }

    private var labelStack: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.spacingS) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    // Coluna fixa: descrições de linhas vizinhas alinham perfeitamente.
                    .frame(width: 16, alignment: .center)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(Theme.bodyFont)
                if let description {
                    Text(description)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

// MARK: - Badge

/// Etiqueta compacta de estado. `filled` para destaque forte.
struct Badge: View {
    private let text: String
    private let systemImage: String?
    private let color: Color
    private let filled: Bool

    init(_ text: String, systemImage: String? = nil, color: Color = .accentColor, filled: Bool = false) {
        self.text = text
        self.systemImage = systemImage
        self.color = color
        self.filled = filled
    }

    // Variantes semânticas prontas — mesma cor em todo o app para o mesmo significado.
    static func success(_ text: String, systemImage: String? = nil, filled: Bool = false) -> Badge {
        Badge(text, systemImage: systemImage, color: .green, filled: filled)
    }
    static func warning(_ text: String, systemImage: String? = nil, filled: Bool = false) -> Badge {
        Badge(text, systemImage: systemImage, color: .orange, filled: filled)
    }
    static func error(_ text: String, systemImage: String? = nil, filled: Bool = false) -> Badge {
        Badge(text, systemImage: systemImage, color: .red, filled: filled)
    }
    static func neutral(_ text: String, systemImage: String? = nil, filled: Bool = false) -> Badge {
        Badge(text, systemImage: systemImage, color: .secondary, filled: filled)
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 9, weight: .bold))
            }
            Text(text)
                .font(Theme.captionFont)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(filled ? Color.white : color)
        .background(
            Capsule(style: .continuous)
                .fill(filled ? color : color.opacity(0.14))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(filled ? Color.clear : color.opacity(0.30), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

// MARK: - EmptyStateView

/// Estado vazio que ensina: símbolo grande, título de 1 linha, subtítulo que
/// diz o que fazer, e ação direta quando existir.
struct EmptyStateView: View {
    private let systemImage: String
    private let title: String
    private let message: String?
    private let actionLabel: String?
    private let action: (() -> Void)?

    init(
        symbol: String,
        title: String,
        message: String? = nil,
        actionLabel: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.systemImage = symbol
        self.title = title
        self.message = message
        self.actionLabel = actionLabel
        self.action = action
    }

    var body: some View {
        VStack(spacing: Theme.spacingL) {
            Image(systemName: systemImage)
                .font(.system(size: 48, weight: .light))
                .foregroundStyle(
                    // Accent suave: presença sem gritar num espaço vazio.
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.85), Color.accentColor.opacity(0.35)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                .accessibilityHidden(true)

            VStack(spacing: Theme.spacingXS) {
                Text(title)
                    .font(Theme.titleFont)
                    .multilineTextAlignment(.center)
                if let message {
                    Text(message)
                        .font(Theme.bodyFont)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let actionLabel, let action {
                Button(actionLabel, action: action)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(Theme.spacingXL)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - ProgressBarRow

/// Barra de progresso com mensagem, porcentagem e cancelamento opcional.
/// `fraction` negativa = indeterminado (spinner linear).
struct ProgressBarRow: View {
    private let state: ProgressState
    private let title: String?
    private let onCancel: (() -> Void)?

    init(_ state: ProgressState, title: String? = nil, onCancel: (() -> Void)? = nil) {
        self.state = state
        self.title = title
        self.onCancel = onCancel
    }

    init(state: ProgressState, title: String? = nil, onCancel: (() -> Void)? = nil) {
        self.init(state, title: title, onCancel: onCancel)
    }

    private var isIndeterminate: Bool { state.fraction < 0 }
    private var clampedFraction: Double { min(max(state.fraction, 0), 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.spacingS) {
                Text(title ?? state.message)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: Theme.spacingS)
                if !isIndeterminate {
                    // monospacedDigit: o número muda sem a linha "dançar".
                    Text("\(Int((clampedFraction * 100).rounded()))%")
                        .font(Theme.captionFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if let onCancel {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(PressableButtonStyle())
                    .help("Cancelar")
                    .accessibilityLabel("Cancelar")
                }
            }
            if isIndeterminate {
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
            } else {
                // Barra fina custom: cantos redondos e animação no ritmo do app.
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                        Capsule(style: .continuous)
                            .fill(Color.accentColor)
                            .frame(width: max(4, geo.size.width * clampedFraction))
                    }
                }
                .frame(height: 4)
                .animation(Theme.Motion.ok(Theme.Motion.standard), value: clampedFraction)
            }
            if title != nil, !state.message.isEmpty, state.message != title {
                Text(state.message)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title ?? state.message)
        .accessibilityValue(isIndeterminate ? "Em andamento" : "\(Int(clampedFraction * 100)) por cento")
    }
}

// MARK: - ToastView

/// Notificação flutuante interna do app. Entra por baixo (a transição já vem
/// embutida — o contêiner só precisa animar a inserção com Motion.emphasized).
struct ToastView: View {
    private let toast: Toast
    private let onAction: (() -> Void)?
    private let onDismiss: (() -> Void)?

    @State private var hovering = false

    init(_ toast: Toast, onAction: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        self.toast = toast
        self.onAction = onAction
        self.onDismiss = onDismiss
    }

    init(toast: Toast, onAction: (() -> Void)? = nil, onDismiss: (() -> Void)? = nil) {
        self.init(toast, onAction: onAction, onDismiss: onDismiss)
    }

    private var tint: Color {
        switch toast.kind {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private var symbol: String {
        switch toast.kind {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingM) {
            // Ícone num quadradinho tingido — identifica o Kind de relance.
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(tint.opacity(0.14))
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(toast.title)
                    .font(Theme.bodyFont.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let message = toast.message, !message.isEmpty {
                    Text(message)
                        .font(Theme.captionFont)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: Theme.spacingS)

            if let label = toast.actionLabel, let onAction {
                Button(label, action: onAction)
                    .buttonStyle(.link)
                    .font(Theme.captionFont)
            }
            if let onDismiss {
                // Fechar quase invisível até o mouse chegar — sem poluir o aviso.
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .opacity(hovering ? 1 : 0.3)
                .help("Fechar aviso")
                .accessibilityLabel("Fechar aviso")
            }
        }
        .padding(.horizontal, Theme.spacingL)
        .padding(.vertical, Theme.spacingM)
        .frame(minWidth: 260, idealWidth: 380, maxWidth: 480, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .fill(Surface.card)
                .shadow(
                    color: Theme.Elevation.floating.color,
                    radius: Theme.Elevation.floating.radius,
                    y: Theme.Elevation.floating.y
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.radiusM, style: .continuous)
                .strokeBorder(tint.opacity(0.35), lineWidth: 1)
        )
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        // Entrada por baixo: o contêiner anima com Theme.Motion.emphasized.
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - WaveformView

/// Barras de nível reutilizáveis (HUD de captura, cartão de reunião).
/// Sem timer interno: a animação vem das mudanças de `samples`/`level`, o que
/// evita consumo de CPU quando nada está gravando. `animated: false` dá a
/// variante estática (player, thumbnails) sem custo de animação.
struct WaveformView: View {
    private let samples: [Float]
    private let level: Float
    private let barCount: Int
    private let color: Color
    private let barWidth: CGFloat
    private let spacing: CGFloat
    private let isActive: Bool
    private let animated: Bool

    init(
        samples: [Float] = [],
        level: Float = 0,
        barCount: Int = 32,
        color: Color = .accentColor,
        barWidth: CGFloat = 3,
        spacing: CGFloat = 3,
        isActive: Bool = true,
        animated: Bool = true
    ) {
        self.samples = samples
        self.level = level
        self.barCount = max(4, barCount)
        self.color = color
        self.barWidth = barWidth
        self.spacing = spacing
        self.isActive = isActive
        self.animated = animated
    }

    /// Perfil determinístico por índice: dá forma de onda mesmo quando só
    /// temos o nível instantâneo (sem histórico de amostras).
    private func syntheticShape(_ index: Int) -> Float {
        let x = Float(index) / Float(barCount - 1)
        let center = 1 - abs(x - 0.5) * 2          // pico no meio
        let ripple = abs(sinf(Float(index) * 1.7)) // textura fixa
        return 0.35 + 0.45 * center + 0.20 * ripple
    }

    private var bars: [Float] {
        guard !samples.isEmpty else {
            return (0..<barCount).map { syntheticShape($0) * max(level, isActive ? 0.06 : 0.02) }
        }
        // Reamostra o histórico para o número de barras pedido.
        return (0..<barCount).map { i in
            let pos = Double(i) / Double(barCount)
            let idx = min(samples.count - 1, Int(pos * Double(samples.count)))
            return samples[max(0, idx)]
        }
    }

    /// Spring do Theme dá o "respiro" orgânico; nil desliga na variante estática.
    private var motion: Animation? {
        animated ? Theme.Motion.ok(Theme.Motion.standard) : nil
    }

    var body: some View {
        GeometryReader { geo in
            let values = bars
            HStack(alignment: .center, spacing: spacing) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    let clamped = CGFloat(min(max(value, 0), 1))
                    Capsule(style: .continuous)
                        .fill(color.opacity(isActive ? 0.55 + 0.45 * Double(clamped) : 0.30))
                        .frame(width: barWidth, height: max(barWidth, clamped * geo.size.height))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .animation(motion, value: samples)
        .animation(motion, value: level)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Nível do áudio")
        .accessibilityValue("\(Int(min(max(level, 0), 1) * 100)) por cento")
    }
}

// MARK: - KindPicker

/// Seletor de `CaptureKind` em três apresentações.
struct KindPicker: View {
    enum Style { case menu, segmented, grid }

    @Binding private var selection: CaptureKind
    private let style: Style
    private let kinds: [CaptureKind]

    init(selection: Binding<CaptureKind>, style: Style = .menu, kinds: [CaptureKind] = CaptureKind.allCases) {
        self._selection = selection
        self.style = style
        self.kinds = kinds.isEmpty ? CaptureKind.allCases : kinds
    }

    init(_ selection: Binding<CaptureKind>, style: Style = .menu) {
        self.init(selection: selection, style: style)
    }

    var body: some View {
        switch style {
        case .menu:
            Picker("Tipo", selection: $selection) {
                ForEach(kinds, id: \.self) { kind in
                    Label(kindLabel(kind), systemImage: kind.symbolName).tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .accessibilityLabel("Tipo da captura")

        case .segmented:
            Picker("Tipo", selection: $selection) {
                ForEach(kinds, id: \.self) { kind in
                    Image(systemName: kind.symbolName)
                        .accessibilityLabel(kindLabel(kind))
                        .tag(kind)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityLabel("Tipo da captura")

        case .grid:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: Theme.spacingS)], spacing: Theme.spacingS) {
                ForEach(kinds, id: \.self) { kind in
                    KindCell(kind: kind, isSelected: selection == kind) {
                        selection = kind
                    }
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.standard), value: selection)
        }
    }
}

/// Célula do grid do KindPicker: usa `KindIcon` (identidade única por tipo)
/// e responde a hover/press como cidadã de macOS.
private struct KindCell: View {
    let kind: CaptureKind
    let isSelected: Bool
    let select: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: select) {
            VStack(spacing: 6) {
                KindIcon(kind: kind, size: 26)
                    .opacity(isSelected || hovering ? 1 : 0.75)
                Text(kindLabel(kind))
                    .font(Theme.captionFont)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.spacingS)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .fill(
                        isSelected
                        ? Theme.accent(for: kind).opacity(0.16)
                        : (hovering ? Color.primary.opacity(0.06) : Surface.subtle)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                    .strokeBorder(
                        isSelected ? Theme.accent(for: kind) : Surface.stroke,
                        lineWidth: isSelected ? 1.5 : 1
                    )
            )
            .foregroundStyle(isSelected ? Theme.accent(for: kind) : Color.primary)
            .contentShape(RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous))
        }
        .buttonStyle(PressableButtonStyle())
        .onHover { inside in
            withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
        }
        .accessibilityLabel(kindLabel(kind))
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }
}

// MARK: - VisualEffectBackground

/// Fundo translúcido nativo (usado pela HUD de captura e pelo onboarding).
struct VisualEffectBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var isEmphasized: Bool = false
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = isEmphasized
        view.autoresizingMask = [.width, .height]
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.isEmphasized = isEmphasized
    }
}

// MARK: - AsyncButton

/// Rótulo padrão do `AsyncButton` (evita `AnyView` na conveniência de texto).
struct AsyncButtonLabel: View {
    let title: String
    let systemImage: String?

    var body: some View {
        if let systemImage {
            Label(title, systemImage: systemImage)
        } else {
            Text(title)
        }
    }
}

/// Botão que roda uma `Task`, mostra spinner e fica desabilitado enquanto
/// corre — impede duplo clique em downloads e chamadas de rede.
@MainActor
struct AsyncButton<Label: View>: View {
    private let role: ButtonRole?
    private let action: () async -> Void
    private let label: Label

    @State private var isRunning = false

    init(role: ButtonRole? = nil, action: @escaping () async -> Void, @ViewBuilder label: () -> Label) {
        self.role = role
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(role: role) {
            guard !isRunning else { return }
            isRunning = true
            Task { @MainActor in
                await action()
                isRunning = false
            }
        } label: {
            // ZStack: o rótulo invisível continua medindo a largura, então o
            // botão NÃO muda de tamanho quando o spinner assume o lugar.
            ZStack {
                label
                    .opacity(isRunning ? 0 : 1)
                if isRunning {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .scaleEffect(0.7)
                }
            }
            .animation(Theme.Motion.ok(Theme.Motion.quick), value: isRunning)
        }
        .disabled(isRunning)
        .accessibilityValue(isRunning ? "Em andamento" : "")
    }
}

extension AsyncButton where Label == AsyncButtonLabel {
    init(_ title: String, systemImage: String? = nil, role: ButtonRole? = nil, action: @escaping () async -> Void) {
        self.init(role: role, action: action) {
            AsyncButtonLabel(title: title, systemImage: systemImage)
        }
    }
}

// MARK: - StarsRow

/// Nota de 1 a 5 em estrelas, com rótulo acessível legível.
struct StarsRow: View {
    private let value: Int
    private let maximum: Int
    private let label: String?
    private let color: Color
    private let symbol: String

    init(value: Int, max maximum: Int = 5, label: String? = nil, color: Color = .accentColor, symbol: String = "star.fill") {
        self.value = value
        self.maximum = Swift.max(1, maximum)
        self.label = label
        self.color = color
        self.symbol = symbol
    }

    var body: some View {
        HStack(spacing: Theme.spacingS) {
            if let label {
                Text(label)
                    .font(Theme.captionFont)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 2) {
                ForEach(1...maximum, id: \.self) { i in
                    Image(systemName: symbol)
                        .font(.system(size: 9))
                        // Vazias em meia opacidade: a forma continua legível,
                        // mas o preenchimento é o que salta aos olhos.
                        .foregroundStyle(i <= value ? color : Color.secondary.opacity(0.5))
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label ?? "Avaliação")
        .accessibilityValue("\(Swift.min(Swift.max(value, 0), maximum)) de \(maximum)")
    }
}

// MARK: - ShortcutRecorderField

/// Captura interativa de atalho global. Delega ao `HotkeyManager`, que é quem
/// sabe ler keyCode/modifiers no nível do sistema.
@MainActor
struct ShortcutRecorderField: View {
    @Binding private var keyCode: UInt32
    @Binding private var modifiers: UInt32
    @ObservedObject private var hotkeys: HotkeyManager
    private let placeholder: String
    private let onChange: (() -> Void)?

    @State private var isRecording = false
    @State private var pulsing = false
    @State private var hovering = false

    init(
        keyCode: Binding<UInt32>,
        modifiers: Binding<UInt32>,
        hotkeys: HotkeyManager,
        placeholder: String = "Clique e pressione o atalho",
        onChange: (() -> Void)? = nil
    ) {
        self._keyCode = keyCode
        self._modifiers = modifiers
        self.hotkeys = hotkeys
        self.placeholder = placeholder
        self.onChange = onChange
    }

    private var currentDescription: String {
        HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers)
    }

    var body: some View {
        HStack(spacing: Theme.spacingS) {
            Button {
                if isRecording { stopRecording() } else { startRecording() }
            } label: {
                HStack(spacing: Theme.spacingS) {
                    Image(systemName: isRecording ? "record.circle" : "keyboard")
                        .foregroundStyle(isRecording ? Color.accentColor : Color.secondary)
                        .frame(width: 16, alignment: .center)
                    Text(isRecording ? "Pressione as teclas…" : (currentDescription.isEmpty ? placeholder : currentDescription))
                        .font(.system(size: 13, weight: isRecording ? .regular : .semibold, design: .rounded))
                        .foregroundStyle(isRecording ? Color.secondary : Color.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, Theme.spacingM)
                .padding(.vertical, 6)
                .frame(minWidth: 170, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .fill(
                            isRecording
                            ? Color.accentColor.opacity(0.08)
                            : (hovering ? Color.primary.opacity(0.06) : Surface.subtle)
                        )
                )
                .overlay(
                    // Gravando: borda accent que pulsa, chamando o teclado.
                    RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                        .strokeBorder(
                            isRecording
                            ? Color.accentColor.opacity(pulsing ? 0.9 : 0.35)
                            : Surface.stroke,
                            lineWidth: isRecording ? 1.5 : 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous))
            }
            .buttonStyle(PressableButtonStyle())
            .onHover { inside in
                withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { hovering = inside }
            }
            .help("Gravar novo atalho de teclado")
            .accessibilityLabel("Gravador de atalho")
            .accessibilityValue(isRecording ? "Gravando" : currentDescription)
            .accessibilityHint("Ative e pressione a combinação de teclas desejada")

            if isRecording {
                Button("Cancelar") { stopRecording() }
                    .buttonStyle(.link)
                    .font(Theme.captionFont)
                    .standardTransition()
            }
        }
        .animation(Theme.Motion.ok(Theme.Motion.standard), value: isRecording)
        .onDisappear {
            // Nunca deixa o monitor global de teclas pendurado.
            if isRecording { hotkeys.endRecordingShortcut(); isRecording = false }
        }
    }

    private func startRecording() {
        isRecording = true
        startPulse()
        hotkeys.beginRecordingShortcut { code, mods in
            keyCode = code
            modifiers = mods
            stopPulse()
            isRecording = false
            onChange?()
        }
    }

    private func stopRecording() {
        hotkeys.endRecordingShortcut()
        stopPulse()
        isRecording = false
    }

    private func startPulse() {
        pulsing = false
        // Respeita Reduzir Movimento: sem animação, a borda fica acesa fixa.
        if let anim = Theme.Motion.ok(Theme.Motion.emphasized) {
            withAnimation(anim.repeatForever(autoreverses: true)) { pulsing = true }
        } else {
            pulsing = true
        }
    }

    private func stopPulse() {
        withAnimation(Theme.Motion.ok(Theme.Motion.quick)) { pulsing = false }
    }
}

// MARK: - FolderPickerRow

/// Linha com caminho + botão que abre um `NSOpenPanel`.
/// `allowsFiles` transforma a linha num seletor de arquivo (ex.: whisper-cli).
@MainActor
struct FolderPickerRow: View {
    private let label: String
    private let description: String?
    @Binding private var path: String
    private let placeholder: String
    private let allowsFiles: Bool
    private let buttonTitle: String
    private let allowsClear: Bool
    private let onChange: ((String) -> Void)?

    init(
        _ label: String,
        description: String? = nil,
        path: Binding<String>,
        placeholder: String = "Nenhuma pasta escolhida",
        allowsFiles: Bool = false,
        buttonTitle: String = "Escolher…",
        allowsClear: Bool = true,
        onChange: ((String) -> Void)? = nil
    ) {
        self.label = label
        self.description = description
        self._path = path
        self.placeholder = placeholder
        self.allowsFiles = allowsFiles
        self.buttonTitle = buttonTitle
        self.allowsClear = allowsClear
        self.onChange = onChange
    }

    var body: some View {
        SettingRow(label, description: description, vertical: true) {
            HStack(spacing: Theme.spacingS) {
                Text(path.isEmpty ? placeholder : path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.spacingS)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                            .fill(Surface.subtle)
                    )

                Button(buttonTitle) { choose() }
                    .help(allowsFiles ? "Escolher arquivo" : "Escolher pasta")
                if allowsClear && !path.isEmpty {
                    Button {
                        path = ""
                        onChange?("")
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Limpar caminho")
                    .accessibilityLabel("Limpar caminho")
                }
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = !allowsFiles
        panel.canChooseFiles = allowsFiles
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = !allowsFiles
        panel.prompt = "Escolher"
        panel.message = label
        if !path.isEmpty {
            let base = allowsFiles ? URL(fileURLWithPath: path).deletingLastPathComponent() : URL(fileURLWithPath: path)
            if FileManager.default.fileExists(atPath: base.path) { panel.directoryURL = base }
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        path = url.path
        onChange?(url.path)
    }
}

// MARK: - CopyableText

/// Texto selecionável com botão de copiar e confirmação visual.
@MainActor
struct CopyableText: View {
    private let text: String
    private let monospaced: Bool
    private let lineLimit: Int?
    private let accessibilityName: String

    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    init(_ text: String, monospaced: Bool = false, lineLimit: Int? = nil, accessibilityName: String = "Texto") {
        self.text = text
        self.monospaced = monospaced
        self.lineLimit = lineLimit
        self.accessibilityName = accessibilityName
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.spacingS) {
            Text(text)
                .font(monospaced ? .system(size: 11, design: .monospaced) : Theme.bodyFont)
                .textSelection(.enabled)
                .lineLimit(lineLimit)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                copy()
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(copied ? Color.green : Color.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .animation(Theme.Motion.ok(Theme.Motion.quick), value: copied)
            .help(copied ? "Copiado" : "Copiar")
            .accessibilityLabel(copied ? "Copiado" : "Copiar \(accessibilityName)")
        }
        .padding(Theme.spacingS)
        .background(
            RoundedRectangle(cornerRadius: Theme.radiusS, style: .continuous)
                .fill(Surface.subtle)
        )
        .onDisappear { resetTask?.cancel() }
    }

    private func copy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        copied = true
        resetTask?.cancel()
        resetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}
