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
