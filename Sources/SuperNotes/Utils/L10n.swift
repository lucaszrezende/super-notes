import Foundation

/// Localização mínima embutida (PT-BR / EN) sem depender de .strings — mantém o
/// bundle simples de montar sem Xcode. `L10n.t("key")` cai no português quando a
/// chave não existir em inglês.
enum L10n {
    nonisolated(unsafe) static var override: UILanguage = .auto

    static var current: String {
        switch override {
        case .pt: return "pt"
        case .en: return "en"
        case .auto:
            let pref = Locale.preferredLanguages.first ?? "en"
            return pref.hasPrefix("pt") ? "pt" : "en"
        }
    }

    static func t(_ key: String, _ args: CVarArg...) -> String {
        let table = current == "pt" ? pt : en
        let raw = table[key] ?? pt[key] ?? key
        return args.isEmpty ? raw : String(format: raw, arguments: args)
    }

    private static let pt: [String: String] = [
        "app.name": "Super Notes",
        "app.tagline": "Fale. O resto ele faz.",
        "capture.listening": "Ouvindo…",
        "capture.transcribing": "Transcrevendo…",
        "capture.thinking": "Entendendo…",
        "capture.saving": "Salvando…",
        "capture.done": "Pronto",
        "capture.hint": "Solte para transcrever · Esc para cancelar",
        "capture.tooShort": "Muito curto",
        "capture.askWhen": "Para quando?",
        "menu.newCapture": "Nova captura",
        "menu.open": "Abrir Super Notes",
        "menu.settings": "Ajustes…",
        "menu.quit": "Sair",
        "menu.today": "Hoje",
        "nav.inbox": "Entrada",
        "nav.agenda": "Agenda",
        "nav.notes": "Notas",
        "nav.meetings": "Reuniões",
        "nav.search": "Busca",
        "nav.settings": "Ajustes",
        "settings.transcription": "Transcrição",
        "settings.intelligence": "Inteligência",
        "settings.integrations": "Integrações",
        "settings.shortcuts": "Atalhos",
        "settings.notifications": "Notificações",
        "settings.privacy": "Privacidade",
        "settings.about": "Sobre",
        "action.save": "Salvar",
        "action.cancel": "Cancelar",
        "action.delete": "Apagar",
        "action.done": "Concluir",
        "action.snooze": "Adiar",
        "action.edit": "Editar",
        "action.download": "Baixar",
        "action.retry": "Tentar de novo",
        "status.open": "Aberto",
        "status.done": "Concluído",
        "status.snoozed": "Adiado",
        "status.archived": "Arquivado",
        "status.cancelled": "Cancelado",
        "empty.notes": "Nenhuma nota ainda. Segure o atalho e fale.",
        "empty.agenda": "Nada na agenda para este período.",
        "review.title": "Confirmar lembrete",
        "review.missingDate": "Faltou a data — diga ou escolha abaixo.",
        "digest.title": "Seu dia",
        "notification.reminder": "Lembrete"
    ]

    private static let en: [String: String] = [
        "app.name": "Super Notes",
        "app.tagline": "Just talk. It handles the rest.",
        "capture.listening": "Listening…",
        "capture.transcribing": "Transcribing…",
        "capture.thinking": "Understanding…",
        "capture.saving": "Saving…",
        "capture.done": "Done",
        "capture.hint": "Release to transcribe · Esc to cancel",
        "capture.tooShort": "Too short",
        "capture.askWhen": "When?",
        "menu.newCapture": "New capture",
        "menu.open": "Open Super Notes",
        "menu.settings": "Settings…",
        "menu.quit": "Quit",
        "menu.today": "Today",
        "nav.inbox": "Inbox",
        "nav.agenda": "Agenda",
        "nav.notes": "Notes",
        "nav.meetings": "Meetings",
        "nav.search": "Search",
        "nav.settings": "Settings",
        "settings.transcription": "Transcription",
        "settings.intelligence": "Intelligence",
        "settings.integrations": "Integrations",
        "settings.shortcuts": "Shortcuts",
        "settings.notifications": "Notifications",
        "settings.privacy": "Privacy",
        "settings.about": "About",
        "action.save": "Save",
        "action.cancel": "Cancel",
        "action.delete": "Delete",
        "action.done": "Complete",
        "action.snooze": "Snooze",
        "action.edit": "Edit",
        "action.download": "Download",
        "action.retry": "Retry",
        "status.open": "Open",
        "status.done": "Done",
        "status.snoozed": "Snoozed",
        "status.archived": "Archived",
        "status.cancelled": "Cancelled",
        "empty.notes": "No notes yet. Hold the shortcut and speak.",
        "empty.agenda": "Nothing scheduled for this range.",
        "review.title": "Confirm reminder",
        "review.missingDate": "Missing date — say it or pick below.",
        "digest.title": "Your day",
        "notification.reminder": "Reminder"
    ]
}
