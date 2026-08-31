import Foundation

/// Máquina de estados de uma captura. Compartilhada entre o `CaptureController`
/// (quem transiciona) e o `CaptureOverlay` (quem desenha).
enum CaptureState: Equatable {
    case idle
    case recording(level: Float, elapsed: TimeInterval)
    case transcribing(fraction: Double, message: String)
    case thinking
    case saving
    case awaitingFollowUp(question: String, draft: Note)
    case review(Note)
    case success(Note, targets: [ProviderID])
    case failure(String, recovery: String?)

    var isBusy: Bool {
        switch self {
        case .idle, .success, .failure, .review, .awaitingFollowUp: return false
        default: return true
        }
    }

    var isVisible: Bool {
        if case .idle = self { return false }
        return true
    }

    var headline: String {
        switch self {
        case .idle: return ""
        case .recording: return L10n.t("capture.listening")
        case .transcribing: return L10n.t("capture.transcribing")
        case .thinking: return L10n.t("capture.thinking")
        case .saving: return L10n.t("capture.saving")
        case .awaitingFollowUp(let q, _): return q
        case .review: return L10n.t("review.title")
        case .success: return L10n.t("capture.done")
        case .failure(let m, _): return m
        }
    }

    static func == (lhs: CaptureState, rhs: CaptureState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.thinking, .thinking), (.saving, .saving): return true
        case let (.recording(l1, e1), .recording(l2, e2)): return l1 == l2 && e1 == e2
        case let (.transcribing(f1, m1), .transcribing(f2, m2)): return f1 == f2 && m1 == m2
        case let (.awaitingFollowUp(q1, n1), .awaitingFollowUp(q2, n2)): return q1 == q2 && n1.id == n2.id
        case let (.review(n1), .review(n2)): return n1 == n2
        case let (.success(n1, t1), .success(n2, t2)): return n1.id == n2.id && t1 == t2
        case let (.failure(m1, r1), .failure(m2, r2)): return m1 == m2 && r1 == r2
        default: return false
        }
    }
}

/// Origem de uma captura — muda o prompt usado e o que é arquivado.
enum CaptureSource: String, Codable, Sendable {
    case voice          // push-to-talk normal
    case meeting        // gravação longa
    case selectedText   // texto selecionado/clipboard
    case manual         // digitado na UI
    case followUp       // resposta a uma pergunta do app
}

struct Toast: Identifiable, Equatable {
    enum Kind: Equatable { case info, success, warning, error }
    let id = UUID()
    var kind: Kind = .info
    var title: String
    var message: String? = nil
    var actionLabel: String? = nil
    var noteID: UUID? = nil

    static func success(_ t: String, _ m: String? = nil) -> Toast { .init(kind: .success, title: t, message: m) }
    static func error(_ t: String, _ m: String? = nil) -> Toast { .init(kind: .error, title: t, message: m) }
    static func info(_ t: String, _ m: String? = nil) -> Toast { .init(kind: .info, title: t, message: m) }
    static func warning(_ t: String, _ m: String? = nil) -> Toast { .init(kind: .warning, title: t, message: m) }
}

enum MainTab: String, CaseIterable, Identifiable, Hashable {
    case inbox, agenda, notes, meetings, search, settings
    var id: String { rawValue }

    var title: String {
        switch self {
        case .inbox: return L10n.t("nav.inbox")
        case .agenda: return L10n.t("nav.agenda")
        case .notes: return L10n.t("nav.notes")
        case .meetings: return L10n.t("nav.meetings")
        case .search: return L10n.t("nav.search")
        case .settings: return L10n.t("nav.settings")
        }
    }

    var symbolName: String {
        switch self {
        case .inbox: return "tray.full"
        case .agenda: return "calendar"
        case .notes: return "note.text"
        case .meetings: return "person.2.wave.2"
        case .search: return "magnifyingglass"
        case .settings: return "gearshape"
        }
    }
}

enum SettingsTab: String, CaseIterable, Identifiable, Hashable {
    case transcription, intelligence, integrations, shortcuts, notifications, privacy, about
    var id: String { rawValue }

    var title: String {
        switch self {
        case .transcription: return L10n.t("settings.transcription")
        case .intelligence: return L10n.t("settings.intelligence")
        case .integrations: return L10n.t("settings.integrations")
        case .shortcuts: return L10n.t("settings.shortcuts")
        case .notifications: return L10n.t("settings.notifications")
        case .privacy: return L10n.t("settings.privacy")
        case .about: return L10n.t("settings.about")
        }
    }

    var symbolName: String {
        switch self {
        case .transcription: return "waveform"
        case .intelligence: return "brain"
        case .integrations: return "app.connected.to.app.below.fill"
        case .shortcuts: return "keyboard"
        case .notifications: return "bell.badge"
        case .privacy: return "lock.shield"
        case .about: return "info.circle"
        }
    }
}
