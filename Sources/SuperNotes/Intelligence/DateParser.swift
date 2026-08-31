import Foundation

// MARK: - Infraestrutura interna
//
// O parser é 100% determinístico: a LLM nunca calcula datas, ela só descreve.
// Toda a resolução acontece aqui, em passos separados e testáveis:
//   1. normalização (minúsculas + sem acentos, com mapa de volta ao texto original)
//   2. regras de instante relativo ("daqui a 2 horas")
//   3. regras de dia ("amanhã", "sexta", "15/03")
//   4. regras de hora ("às 15h30", "3 da tarde")
//   5. combinação + regras semânticas de rolagem para o futuro

/// Cache de regex compiladas. `NSRegularExpression` é caro de construir e o
/// parser roda a cada captura de voz, várias vezes por frase.
private enum DPRegexCache {
    private static let store = Locked<[String: NSRegularExpression]>([:])

    static func get(_ pattern: String) -> NSRegularExpression? {
        if let cached = store.withLock({ $0[pattern] }) { return cached }
        do {
            let re = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
            store.withLock { $0[pattern] = re }
            return re
        } catch {
            // Regex inválida é bug de programação, mas nunca deve derrubar o app:
            // a regra simplesmente não casa e as outras continuam valendo.
            Log.error(error, context: "regex inválida no DateParser: \(pattern)", category: "dateparser")
            return nil
        }
    }
}

/// Texto normalizado (minúsculo, sem acentos) que sabe voltar para o original.
/// Guardar o mapa de índices é o que permite devolver `matchedText` com a
/// acentuação e a caixa que o usuário realmente falou.
private struct DPNormalized {
    let raw: NSString
    let text: String
    let ns: NSString
    /// Para cada unidade UTF-16 do texto normalizado, o offset UTF-16 correspondente
    /// no texto original. Tem um sentinela no fim para permitir ranges exclusivos.
    private let map: [Int]

    private static let foldingLocale = Locale(identifier: "en_US_POSIX")

    init(_ input: String) {
        let rawNS = input as NSString
        var out = ""
        out.reserveCapacity(input.count)
        var indices: [Int] = []
        indices.reserveCapacity(input.count + 1)
        var offset = 0
        for ch in input {
            let len = String(ch).utf16.count
            let piece: String
            if ch.isWhitespace {
                // Qualquer espaço vira " " para simplificar os padrões (\n, tab, NBSP).
                piece = " "
            } else if let ascii = ch.asciiValue {
                // Atalho para o caso comum: ASCII não precisa de folding (caro em
                // transcrições longas de reunião).
                piece = (ascii >= 65 && ascii <= 90)
                    ? String(UnicodeScalar(ascii + 32))
                    : String(ch)
            } else {
                let folded = String(ch).folding(
                    options: [.diacriticInsensitive, .caseInsensitive],
                    locale: DPNormalized.foldingLocale
                )
                piece = folded.isEmpty ? String(ch) : folded
            }
            out += piece
            for _ in 0..<piece.utf16.count { indices.append(offset) }
            offset += len
        }
        indices.append(rawNS.length)
        self.raw = rawNS
        self.text = out
        self.ns = out as NSString
        self.map = indices
    }

    var fullRange: NSRange { NSRange(location: 0, length: ns.length) }

    /// Recorta o trecho ORIGINAL correspondente a um range do texto normalizado.
    func originalSubstring(_ range: NSRange) -> String? {
        guard range.location >= 0, range.length >= 0 else { return nil }
        let end = range.location + range.length
        guard end < map.count else { return nil }
        let start = map[range.location]
        let stop = map[end]
        guard start <= stop, stop <= raw.length else { return nil }
        let slice = raw.substring(with: NSRange(location: start, length: stop - start))
        let trimmed = slice.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func substring(_ range: NSRange) -> String? {
        guard range.location != NSNotFound,
              range.location >= 0,
              range.location + range.length <= ns.length else { return nil }
        return ns.substring(with: range)
    }
}

// MARK: - DateParser

struct DateParser {

    struct Resolved: Equatable {
        var date: Date
        var isAllDay: Bool
        var hadExplicitTime: Bool
        var matchedText: String?
    }

    let now: Date
    let calendar: Calendar
    let defaultHour: Int
    let defaultMinute: Int

    init(now: Date = Date(), calendar: Calendar = .current,
         defaultHour: Int = 9, defaultMinute: Int = 0) {
        self.now = now
        self.calendar = calendar
        // Clamp defensivo: valor fora da faixa viria dos Ajustes e quebraria
        // `DateComponents` silenciosamente.
        self.defaultHour = min(max(defaultHour, 0), 23)
        self.defaultMinute = min(max(defaultMinute, 0), 59)
    }

    // MARK: Tipos internos

    /// Como empurrar para o futuro quando a data/hora resolvida já passou.
    private enum Rollover {
        case none   // o usuário fixou o dia (data de calendário, "ontem", "amanhã")
        case day    // não houve dia explícito → joga para amanhã
        case week   // dia da semana sem qualificador → joga para a semana seguinte
    }

    private struct DayCandidate {
        var day: Date          // início do dia
        var range: NSRange
        var rollover: Rollover
    }

    private struct TimeCandidate {
        var hour: Int
        var minute: Int
        var range: NSRange
        /// true quando o número é ambíguo em 12h ("às 8", "at 8") — sem am/pm nem período.
        var ambiguous: Bool
    }

    private struct InstantCandidate {
        var date: Date
        var range: NSRange
    }

    // MARK: - API pública

    /// Resolve um `DateSpec` vindo da LLM. A LLM descreve; quem calcula é aqui.
    func resolve(_ spec: DateSpec) -> Resolved? {
        switch spec.kind {
        case .none:
            return nil

        case .phrase:
            guard let phrase = spec.phrase?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !phrase.isEmpty else { return nil }
            return parse(phrase)

        case .relative:
            // Medido com qwen3:4b real: o modelo devolve kind="relative" com
            // amount e unit NULOS, só com a frase ("daqui a duas horas").
            // Desistir aqui faria o lembrete perder a hora em silêncio.
            guard let amount = spec.amount, let unit = spec.unit, amount != 0 else {
                return resolveFromPhrase(spec)
            }
            return resolveRelative(amount: amount, unit: unit, matched: spec.phrase)

        case .absolute:
            let day = spec.date.flatMap { parseISODate($0) }
            let time = spec.time.flatMap { parseClockString($0) }
            // Mesma defesa: kind="absolute" sem date nem time ainda pode trazer
            // a expressão literal utilizável em `phrase`.
            guard day != nil || time != nil else { return resolveFromPhrase(spec) }

            let anchor = day ?? calendar.startOfDay(for: now)
            let hour = time?.hour ?? defaultHour
            let minute = time?.minute ?? defaultMinute
            var date = combine(day: anchor, hour: hour, minute: minute)
            // Só hora, sem dia: vale a mesma regra da linguagem natural.
            if day == nil, date <= now {
                date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
            }
            return Resolved(date: date,
                            isAllDay: (day != nil && time == nil),
                            hadExplicitTime: time != nil,
                            matchedText: spec.phrase)
        }
    }

    /// Varre texto livre e devolve a primeira menção de data/hora.
    /// Último recurso comum a todos os kinds estruturados: quando o modelo
    /// declara um kind mas não preenche os campos, a expressão literal quase
    /// sempre continua em `phrase`. Regra geral do parser: `phrase` é a última
    /// tentativa antes de devolver nil.
    private func resolveFromPhrase(_ spec: DateSpec) -> Resolved? {
        guard let phrase = spec.phrase?.trimmingCharacters(in: .whitespacesAndNewlines),
              !phrase.isEmpty else { return nil }
        return parse(phrase)
    }

    func parse(_ text: String) -> Resolved? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let n = DPNormalized(trimmed)

        // Duração ("por 2 horas") não é horário: o trecho é bloqueado para as
        // regras de hora não confundirem "2 horas" com "às 2".
        var excluded: [NSRange] = []
        if let durationRange = durationMatch(n)?.range { excluded.append(durationRange) }

        // Um instante relativo seguido de "antes"/"before" é um pedido de ALARME
        // ("...e avisa meia hora antes"), não o horário do compromisso. Medido com
        // qwen3:4b real: o modelo cola essa sobra dentro da expressão de tempo.
        // Bloquear o trecho impede que "meia hora" vire o horário do lembrete.
        for r in alarmOffsetRanges(n) { excluded.append(r) }

        // Passo 2: candidato a instante relativo curto ("daqui a 2 horas").
        let instant = matchInstant(n, excluding: excluded)

        // Passo 3 e 4: dia e hora, independentes.
        var dayExcluded = excluded
        if let instant { dayExcluded.append(instant.range) }
        let day = matchDay(n, excluding: dayExcluded)
        var timeExcluded = dayExcluded
        if let day { timeExcluded.append(day.range) }
        let time = matchTime(n, excluding: timeExcluded)

        // REGRA: a PRIMEIRA expressão temporal do texto vence. Sem isso, um
        // instante relativo no fim da frase ("...e avisa meia hora antes")
        // sobrescreve um dia e hora explícitos no começo ("quinta às três"),
        // e o lembrete vai para o horário errado sem nenhum aviso.
        if let instant {
            let others = [day?.range.location, time?.range.location].compactMap { $0 }
            let instantWins = others.isEmpty || instant.range.location < (others.min() ?? Int.max)
            if instantWins {
                return Resolved(date: instant.date, isAllDay: false, hadExplicitTime: true,
                                matchedText: n.originalSubstring(instant.range))
            }
        }

        guard day != nil || time != nil else { return nil }

        // Passo 5: combinação.
        let anchor = day?.day ?? calendar.startOfDay(for: now)
        var hour = defaultHour
        var minute = defaultMinute
        if let time {
            hour = time.hour
            minute = time.minute
            // Desambiguação de 12 horas ("às 8", "at 8", sem am/pm nem período).
            if time.ambiguous, hour >= 1, hour <= 11 {
                if day == nil {
                    // Sem dia fixado: vale a próxima ocorrência ainda hoje.
                    let asIs = combine(day: anchor, hour: hour, minute: minute)
                    let pm = combine(day: anchor, hour: hour + 12, minute: minute)
                    if asIs <= now && pm > now { hour += 12 }
                } else if hour <= 6 {
                    // Com dia fixado ("amanhã às 3"), 1h–6h quase nunca é madrugada.
                    hour += 12
                }
            }
        }

        var result = combine(day: anchor, hour: hour, minute: minute)
        if result <= now {
            switch day?.rollover ?? .day {
            case .day:
                result = calendar.date(byAdding: .day, value: 1, to: result) ?? result
            case .week:
                result = calendar.date(byAdding: .day, value: 7, to: result) ?? result
            case .none:
                break
            }
        }

        let ranges = [day?.range, time?.range].compactMap { $0 }
        return Resolved(date: result,
                        isAllDay: time == nil,
                        hadExplicitTime: time != nil,
                        matchedText: mergedOriginalText(ranges, n))
    }

    /// Recorrência ("toda segunda", "a cada 2 semanas", "every friday").
    func parseRecurrence(_ text: String) -> RecurrenceSpec? {
        RecurrenceParser.parse(text)
    }

    /// Duração explícita ("por 2 horas", "reunião de 30 min") em minutos.
    func parseDuration(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return durationMatch(DPNormalized(trimmed))?.minutes
    }

    // MARK: - Passo 2: instantes relativos

    /// Trechos que são pedido de alarme, não horário do compromisso:
    /// "avisa meia hora antes", "me lembra 15 minutos antes", "10 min before".
    /// Devolvidos para exclusão para que nenhuma regra de data/hora os consuma.
    private func alarmOffsetRanges(_ n: DPNormalized) -> [NSRange] {
        let pattern = #"(?:avisa|avise|avisar|lembra|lembre|lembrar|alerta|alertar|alarme|notifica|notificar|remind|alert|notify)?\s*"# +
                      #"(?:me\s+)?(?:com\s+)?"# +
                      #"(\d{1,3}|um|uma|dois|duas|tres|meia|quinze|trinta|quarenta|sessenta|half|an|a|one|two|fifteen|thirty)"# +
                      #"\s*(minuto|minutos|min|mins|m|hora|horas|h|hour|hours|dia|dias|day|days|semana|semanas|week|weeks)?"# +
                      #"\s*(?:antes|before|de\s+anteced[êe]ncia|antecedencia)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: n.text, options: [], range: n.fullRange).map { $0.range }
    }

    private func matchInstant(_ n: DPNormalized, excluding: [NSRange]) -> InstantCandidate? {
        // "uma hora e meia", "hora e meia" → 90 min.
        if let m = firstMatch(Patterns.hourAndHalf, n, excluding: excluding),
           let d = calendar.date(byAdding: .minute, value: 90, to: now) {
            return InstantCandidate(date: d, range: m.range)
        }
        // "meia hora", "half an hour" → 30 min.
        if let m = firstMatch(Patterns.halfHour, n, excluding: excluding),
           let d = calendar.date(byAdding: .minute, value: 30, to: now) {
            return InstantCandidate(date: d, range: m.range)
        }
        // "daqui a N minutos/horas", "in N hours", "N min".
        for candidate in relativeMatches(n, excluding: excluding) {
            switch candidate.unit {
            case .minute:
                if let d = calendar.date(byAdding: .minute, value: candidate.amount, to: now) {
                    return InstantCandidate(date: d, range: candidate.range)
                }
            case .hour:
                if let d = calendar.date(byAdding: .hour, value: candidate.amount, to: now) {
                    return InstantCandidate(date: d, range: candidate.range)
                }
            default:
                continue   // dias/semanas/meses/anos viram âncora de dia, não instante
            }
        }
        return nil
    }

    private struct RelativeCandidate {
        var amount: Int
        var unit: RelativeUnit
        var range: NSRange
    }

    private func relativeMatches(_ n: DPNormalized, excluding: [NSRange]) -> [RelativeCandidate] {
        var out: [RelativeCandidate] = []
        for pattern in [Patterns.relativeWithPrefix, Patterns.relativeBareMinutes] {
            guard let re = DPRegexCache.get(pattern) else { continue }
            for m in re.matches(in: n.text, options: [], range: n.fullRange) {
                if overlaps(m.range, excluding) { continue }
                guard let rawAmount = group(m, 1, n), let amount = Self.numberValue(rawAmount),
                      let rawUnit = group(m, 2, n), let unit = Self.unitValue(rawUnit) else { continue }
                guard amount > 0, amount <= 5000 else { continue }
                out.append(RelativeCandidate(amount: amount, unit: unit, range: m.range))
            }
        }
        return out.sorted { $0.range.location < $1.range.location }
    }

    private func resolveRelative(amount: Int, unit: RelativeUnit, matched: String?) -> Resolved? {
        switch unit {
        case .minute, .hour:
            let comp = unit == .minute ? DateComponents(minute: amount) : DateComponents(hour: amount)
            guard let d = calendar.date(byAdding: comp, to: now) else { return nil }
            return Resolved(date: d, isAllDay: false, hadExplicitTime: true, matchedText: matched)
        case .day, .week, .month, .year:
            guard let anchor = addingCalendarUnits(amount: amount, unit: unit, to: now) else { return nil }
            let date = combine(day: anchor, hour: defaultHour, minute: defaultMinute)
            return Resolved(date: date, isAllDay: true, hadExplicitTime: false, matchedText: matched)
        }
    }

    /// Aritmética de calendário de verdade — meses e anos nunca viram "N segundos".
    private func addingCalendarUnits(amount: Int, unit: RelativeUnit, to date: Date) -> Date? {
        var comp = DateComponents()
        switch unit {
        case .minute: comp.minute = amount
        case .hour: comp.hour = amount
        case .day: comp.day = amount
        case .week: comp.day = amount * 7      // evita depender de firstWeekday
        case .month: comp.month = amount
        case .year: comp.year = amount
        }
        return calendar.date(byAdding: comp, to: date)
    }

    // MARK: - Passo 3: regras de dia

    private func matchDay(_ n: DPNormalized, excluding: [NSRange]) -> DayCandidate? {
        // A ordem importa: do mais específico para o mais genérico.
        let rules: [(DPNormalized, [NSRange]) -> DayCandidate?] = [
            dayFromISODate,
            dayFromNumericDateWithYear,
            dayFromNumericDate,
            dayFromPortugueseMonth,
            dayFromEnglishMonthFirst,
            dayFromEnglishDayFirst,
            dayFromCompoundKeyword,
            dayFromSimpleKeyword,
            dayFromWeekendOrMonthEdge,
            dayFromNextPeriod,
            dayFromWeekday,
            dayFromDayOfMonth,
            dayFromRelativeUnits
        ]
        for rule in rules {
            if let hit = rule(n, excluding) { return hit }
        }
        return nil
    }

    private func dayFromISODate(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.isoDate, n, excluding: excluding),
              let y = intGroup(m, 1, n), let mo = intGroup(m, 2, n), let d = intGroup(m, 3, n),
              let date = makeDay(year: y, month: mo, day: d) else { return nil }
        return DayCandidate(day: date, range: m.range, rollover: .none)
    }

    private func dayFromNumericDateWithYear(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.numericDateYear, n, excluding: excluding),
              let d = intGroup(m, 1, n), let mo = intGroup(m, 2, n), var y = intGroup(m, 3, n)
        else { return nil }
        if y < 100 { y += 2000 }   // "15/03/27"
        guard let date = makeDay(year: y, month: mo, day: d) else { return nil }
        return DayCandidate(day: date, range: m.range, rollover: .none)
    }

    private func dayFromNumericDate(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.numericDate, n, excluding: excluding),
              let d = intGroup(m, 1, n), let mo = intGroup(m, 2, n) else { return nil }
        guard let date = dayInFuture(month: mo, day: d) else { return nil }
        return DayCandidate(day: date, range: m.range, rollover: .none)
    }

    private func dayFromPortugueseMonth(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.ptMonthDate, n, excluding: excluding),
              let d = intGroup(m, 1, n),
              let name = group(m, 2, n), let mo = Self.monthValue(name) else { return nil }
        return monthDayCandidate(day: d, month: mo, year: intGroup(m, 3, n), range: m.range)
    }

    private func dayFromEnglishMonthFirst(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.enMonthFirst, n, excluding: excluding),
              let name = group(m, 1, n), let mo = Self.monthValue(name),
              let d = intGroup(m, 2, n) else { return nil }
        return monthDayCandidate(day: d, month: mo, year: intGroup(m, 3, n), range: m.range)
    }

    private func dayFromEnglishDayFirst(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.enDayFirst, n, excluding: excluding),
              let d = intGroup(m, 1, n),
              let name = group(m, 2, n), let mo = Self.monthValue(name) else { return nil }
        return monthDayCandidate(day: d, month: mo, year: intGroup(m, 3, n), range: m.range)
    }

    private func monthDayCandidate(day: Int, month: Int, year: Int?, range: NSRange) -> DayCandidate? {
        if let year {
            guard let date = makeDay(year: year, month: month, day: day) else { return nil }
            return DayCandidate(day: date, range: range, rollover: .none)
        }
        guard let date = dayInFuture(month: month, day: day) else { return nil }
        return DayCandidate(day: date, range: range, rollover: .none)
    }

    /// "depois de amanhã" / "anteontem" — precisam vir antes de "amanhã"/"ontem".
    private func dayFromCompoundKeyword(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        if let m = firstMatch(Patterns.dayAfterTomorrow, n, excluding: excluding),
           let d = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: now)) {
            return DayCandidate(day: d, range: m.range, rollover: .none)
        }
        if let m = firstMatch(Patterns.dayBeforeYesterday, n, excluding: excluding),
           let d = calendar.date(byAdding: .day, value: -2, to: calendar.startOfDay(for: now)) {
            return DayCandidate(day: d, range: m.range, rollover: .none)
        }
        return nil
    }

    private func dayFromSimpleKeyword(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        let table: [(String, Int)] = [
            (Patterns.tomorrow, 1),
            (Patterns.yesterday, -1),
            (Patterns.today, 0)
        ]
        var best: (NSRange, Int)?
        for (pattern, offset) in table {
            guard let m = firstMatch(pattern, n, excluding: excluding) else { continue }
            if best == nil || m.range.location < (best?.0.location ?? Int.max) {
                best = (m.range, offset)
            }
        }
        guard let (range, offset) = best,
              let d = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))
        else { return nil }
        return DayCandidate(day: d, range: range, rollover: .none)
    }

    private func dayFromWeekendOrMonthEdge(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        // "fim de semana" → o sábado que vem (hoje conta se hoje for sábado).
        if let m = firstMatch(Patterns.weekend, n, excluding: excluding),
           let d = nextWeekday(7, strict: false) {
            return DayCandidate(day: d, range: m.range, rollover: .none)
        }
        // "fim do mês" → último dia do mês corrente.
        if let m = firstMatch(Patterns.endOfMonth, n, excluding: excluding),
           let d = lastDayOfMonth(of: now) {
            return DayCandidate(day: d, range: m.range, rollover: .none)
        }
        // "início do mês" → dia 1 do mês corrente se ainda não passou, senão do próximo.
        if let m = firstMatch(Patterns.startOfMonth, n, excluding: excluding),
           let d = upcomingFirstOfMonth() {
            return DayCandidate(day: d, range: m.range, rollover: .none)
        }
        return nil
    }

    private func dayFromNextPeriod(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        // "semana que vem" = +7 dias (mesmo dia da semana), previsível para lembretes.
        let table: [(String, RelativeUnit)] = [
            (Patterns.nextWeek, .week),
            (Patterns.nextMonth, .month),
            (Patterns.nextYear, .year)
        ]
        for (pattern, unit) in table {
            guard let m = firstMatch(pattern, n, excluding: excluding),
                  let d = addingCalendarUnits(amount: 1, unit: unit, to: calendar.startOfDay(for: now))
            else { continue }
            return DayCandidate(day: calendar.startOfDay(for: d), range: m.range, rollover: .none)
        }
        return nil
    }

    private func dayFromWeekday(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.weekday, n, excluding: excluding),
              let name = group(m, 2, n), let target = Self.weekdayValue(name) else { return nil }
        let qualifier = group(m, 1, n)?.trimmingCharacters(in: .whitespaces) ?? ""
        let trailing = group(m, 3, n) ?? ""
        // "próxima terça" / "terça que vem" pulam a ocorrência de hoje.
        let strict = Self.strictWeekdayQualifiers.contains(qualifier) || !trailing.isEmpty
        guard let d = nextWeekday(target, strict: strict) else { return nil }
        return DayCandidate(day: d, range: m.range, rollover: strict ? .none : .week)
    }

    private func dayFromDayOfMonth(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        guard let m = firstMatch(Patterns.dayOfMonth, n, excluding: excluding),
              let d = intGroup(m, 1, n), (1...31).contains(d) else { return nil }
        var comps = calendar.dateComponents([.year, .month], from: now)
        comps.day = d
        comps.hour = 0; comps.minute = 0; comps.second = 0
        guard var date = calendar.date(from: comps) else { return nil }
        if date < calendar.startOfDay(for: now) {
            guard let next = calendar.date(byAdding: .month, value: 1, to: date) else { return nil }
            date = next
        }
        return DayCandidate(day: calendar.startOfDay(for: date), range: m.range, rollover: .none)
    }

    private func dayFromRelativeUnits(_ n: DPNormalized, _ excluding: [NSRange]) -> DayCandidate? {
        for candidate in relativeMatches(n, excluding: excluding) {
            switch candidate.unit {
            case .day, .week, .month, .year:
                guard let d = addingCalendarUnits(amount: candidate.amount, unit: candidate.unit, to: now)
                else { continue }
                return DayCandidate(day: calendar.startOfDay(for: d), range: candidate.range, rollover: .none)
            default:
                continue
            }
        }
        return nil
    }

    // MARK: - Passo 4: regras de hora

    private func matchTime(_ n: DPNormalized, excluding: [NSRange]) -> TimeCandidate? {
        let rules: [(DPNormalized, [NSRange]) -> TimeCandidate?] = [
            timeFromMinutesTo,
            timeFromNoonMidnight,
            timeFromClockWithMeridiem,
            timeFromClock,
            timeFromMeridiem,
            timeFromDayPartNumber,
            timeFromHourMarker,
            timeFromBareHour,
            timeFromDayPartWithPrefix,
            timeFromBareDayPart
        ]
        for rule in rules {
            if let hit = rule(n, excluding) { return hit }
        }
        return nil
    }

    /// "quinze para as três" → 14:45.
    private func timeFromMinutesTo(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.minutesTo, n, excluding: excluding),
              let rawMinutes = group(m, 1, n), let minutes = Self.numberValue(rawMinutes),
              let rawHour = group(m, 2, n), let hour = Self.numberValue(rawHour),
              (1...59).contains(minutes), (1...23).contains(hour) else { return nil }
        let h = (hour + 23) % 24        // hora anterior
        let mm = 60 - minutes
        return TimeCandidate(hour: h, minute: mm, range: m.range, ambiguous: hour <= 12)
    }

    private func timeFromNoonMidnight(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        if let m = firstMatch(Patterns.noon, n, excluding: excluding) {
            let extra = group(m, 1, n).flatMap { Self.halfOrQuarter($0) } ?? 0
            return TimeCandidate(hour: 12, minute: extra, range: m.range, ambiguous: false)
        }
        if let m = firstMatch(Patterns.midnight, n, excluding: excluding) {
            let extra = group(m, 1, n).flatMap { Self.halfOrQuarter($0) } ?? 0
            return TimeCandidate(hour: 0, minute: extra, range: m.range, ambiguous: false)
        }
        return nil
    }

    /// "3:30 pm", "8:15am"
    private func timeFromClockWithMeridiem(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.clockMeridiem, n, excluding: excluding),
              let h = intGroup(m, 1, n), let mm = intGroup(m, 2, n),
              let mer = group(m, 3, n), (0...12).contains(h), (0...59).contains(mm) else { return nil }
        return TimeCandidate(hour: Self.applyMeridiem(h, mer), minute: mm, range: m.range, ambiguous: false)
    }

    /// "15:30", "15h30"
    private func timeFromClock(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.clock, n, excluding: excluding),
              let h = intGroup(m, 1, n), let mm = intGroup(m, 2, n),
              (0...23).contains(h), (0...59).contains(mm) else { return nil }
        return TimeCandidate(hour: h, minute: mm, range: m.range, ambiguous: false)
    }

    /// "8pm", "8 pm"
    private func timeFromMeridiem(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.meridiem, n, excluding: excluding),
              let h = intGroup(m, 1, n), let mer = group(m, 2, n),
              (0...12).contains(h) else { return nil }
        return TimeCandidate(hour: Self.applyMeridiem(h, mer), minute: 0, range: m.range, ambiguous: false)
    }

    /// "3 da tarde", "9 da manhã", "2 da madrugada", "8 da noite"
    private func timeFromDayPartNumber(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.hourWithDayPart, n, excluding: excluding),
              let h = intGroup(m, 1, n), let part = group(m, 3, n), (0...12).contains(h) else { return nil }
        let extra = group(m, 2, n).flatMap { Self.halfOrQuarter($0) } ?? 0
        var hour = h
        switch part {
        case "tarde", "afternoon":
            if hour < 12 { hour += 12 }
        case "noite", "night", "evening":
            hour = hour == 12 ? 0 : (hour < 12 ? hour + 12 : hour)
        case "manha", "morning":
            if hour == 12 { hour = 0 }
        case "madrugada":
            if hour == 12 { hour = 0 }
        default:
            break
        }
        return TimeCandidate(hour: hour % 24, minute: extra, range: m.range, ambiguous: false)
    }

    /// "às 15h", "15h", "às 15 horas"
    private func timeFromHourMarker(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        for pattern in [Patterns.hourWithH, Patterns.hourWithWord] {
            guard let m = firstMatch(pattern, n, excluding: excluding),
                  let h = intGroup(m, 1, n), (0...23).contains(h) else { continue }
            let extra = group(m, 2, n).flatMap { Self.halfOrQuarter($0) } ?? 0
            return TimeCandidate(hour: h, minute: extra, range: m.range, ambiguous: h >= 1 && h <= 11)
        }
        return nil
    }

    /// "at 8", "às 8"
    private func timeFromBareHour(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.bareHour, n, excluding: excluding),
              let h = intGroup(m, 1, n), (0...23).contains(h) else { return nil }
        let extra = group(m, 2, n).flatMap { Self.halfOrQuarter($0) } ?? 0
        return TimeCandidate(hour: h, minute: extra, range: m.range, ambiguous: h >= 1 && h <= 11)
    }

    /// "de manhã", "à noite", "no fim da tarde" — prefixo entra no trecho casado.
    private func timeFromDayPartWithPrefix(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.dayPartWithPrefix, n, excluding: excluding),
              let part = group(m, 1, n), let hm = Self.dayPartHours[part] else { return nil }
        return TimeCandidate(hour: hm.0, minute: hm.1, range: m.range, ambiguous: false)
    }

    private func timeFromBareDayPart(_ n: DPNormalized, _ excluding: [NSRange]) -> TimeCandidate? {
        guard let m = firstMatch(Patterns.dayPartBare, n, excluding: excluding),
              let part = group(m, 1, n), let hm = Self.dayPartHours[part] else { return nil }
        return TimeCandidate(hour: hm.0, minute: hm.1, range: m.range, ambiguous: false)
    }

    // MARK: - Duração

    private struct DurationMatch {
        var minutes: Int
        var range: NSRange
    }

    private func durationMatch(_ n: DPNormalized) -> DurationMatch? {
        // "de 1h30", "por 2h15"
        if let m = firstMatch(Patterns.durationHM, n, excluding: []),
           let h = intGroup(m, 1, n), let mm = intGroup(m, 2, n), (0...59).contains(mm) {
            return clampDuration(h * 60 + mm, m.range)
        }
        // "por uma hora e meia"
        if let m = firstMatch(Patterns.durationHourAndHalf, n, excluding: []) {
            return clampDuration(90, m.range)
        }
        // "por meia hora", "for half an hour"
        if let m = firstMatch(Patterns.durationHalfHour, n, excluding: []) {
            return clampDuration(30, m.range)
        }
        // "por 2 horas", "de 30 min", "for 45 minutes"
        if let m = firstMatch(Patterns.durationGeneric, n, excluding: []),
           let rawAmount = group(m, 1, n), let amount = Self.numberValue(rawAmount),
           let rawUnit = group(m, 2, n), let unit = Self.unitValue(rawUnit) {
            let extra = group(m, 3, n).flatMap { Self.halfOrQuarter($0) } ?? 0
            switch unit {
            case .minute: return clampDuration(amount, m.range)
            case .hour: return clampDuration(amount * 60 + extra, m.range)
            case .day: return clampDuration(amount * 24 * 60, m.range)
            default: return nil
            }
        }
        return nil
    }

    private func clampDuration(_ minutes: Int, _ range: NSRange) -> DurationMatch? {
        guard minutes > 0, minutes <= 60 * 24 * 30 else { return nil }
        return DurationMatch(minutes: minutes, range: range)
    }

    // MARK: - Helpers de calendário

    private func combine(day: Date, hour: Int, minute: Int) -> Date {
        var comps = calendar.dateComponents([.year, .month, .day], from: day)
        comps.hour = min(max(hour, 0), 23)
        comps.minute = min(max(minute, 0), 59)
        comps.second = 0
        comps.nanosecond = 0
        return calendar.date(from: comps) ?? day
    }

    private func makeDay(year: Int, month: Int, day: Int) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day), year >= 1900, year <= 2999 else { return nil }
        var comps = DateComponents()
        comps.year = year; comps.month = month; comps.day = day
        comps.hour = 0; comps.minute = 0; comps.second = 0
        guard let date = calendar.date(from: comps) else { return nil }
        // Rejeita "31 de fevereiro": o calendário normaliza silenciosamente.
        guard calendar.component(.day, from: date) == day,
              calendar.component(.month, from: date) == month else { return nil }
        return calendar.startOfDay(for: date)
    }

    /// Dia/mês sem ano: usa o ano corrente e pula para o próximo se já passou.
    private func dayInFuture(month: Int, day: Int) -> Date? {
        let year = calendar.component(.year, from: now)
        guard let candidate = makeDay(year: year, month: month, day: day) else { return nil }
        if candidate < calendar.startOfDay(for: now) {
            return makeDay(year: year + 1, month: month, day: day)
        }
        return candidate
    }

    /// `strict` = pula a ocorrência de hoje ("próxima terça" numa terça).
    private func nextWeekday(_ target: Int, strict: Bool) -> Date? {
        guard (1...7).contains(target) else { return nil }
        let current = calendar.component(.weekday, from: now)
        var delta = (target - current + 7) % 7
        if strict && delta == 0 { delta = 7 }
        return calendar.date(byAdding: .day, value: delta, to: calendar.startOfDay(for: now))
    }

    private func lastDayOfMonth(of date: Date) -> Date? {
        guard let range = calendar.range(of: .day, in: .month, for: date) else { return nil }
        var comps = calendar.dateComponents([.year, .month], from: date)
        comps.day = range.upperBound - 1
        comps.hour = 0; comps.minute = 0; comps.second = 0
        return calendar.date(from: comps).map { calendar.startOfDay(for: $0) }
    }

    private func upcomingFirstOfMonth() -> Date? {
        var comps = calendar.dateComponents([.year, .month], from: now)
        comps.day = 1
        comps.hour = 0; comps.minute = 0; comps.second = 0
        guard let first = calendar.date(from: comps) else { return nil }
        if first >= calendar.startOfDay(for: now) { return calendar.startOfDay(for: first) }
        return calendar.date(byAdding: .month, value: 1, to: first).map { calendar.startOfDay(for: $0) }
    }

    private func parseISODate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        // Aceita "2026-03-15" e "2026-03-15T10:00" (a parte de hora é ignorada aqui).
        let head = String(s.prefix(10))
        let parts = head.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2])
        else { return nil }
        return makeDay(year: y, month: m, day: d)
    }

    private func parseClockString(_ raw: String) -> (hour: Int, minute: Int)? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        let parts = s.split(separator: ":")
        guard let h = Int(parts.first.map(String.init) ?? ""), (0...23).contains(h) else { return nil }
        var minute = 0
        if parts.count > 1 {
            guard let m = Int(parts[1].prefix(2)), (0...59).contains(m) else { return nil }
            minute = m
        }
        return (h, minute)
    }

    // MARK: - Helpers de regex

    /// Primeira ocorrência que não cai num trecho já reservado. Usa enumeração
    /// com parada antecipada — em transcrição de reunião, montar o array inteiro
    /// de matches só para usar o primeiro sai caro.
    private func firstMatch(_ pattern: String, _ n: DPNormalized, excluding: [NSRange]) -> NSTextCheckingResult? {
        guard let re = DPRegexCache.get(pattern) else { return nil }
        var found: NSTextCheckingResult?
        re.enumerateMatches(in: n.text, options: [], range: n.fullRange) { match, _, stop in
            guard let match else { return }
            if overlaps(match.range, excluding) { return }
            found = match
            stop.pointee = true
        }
        return found
    }

    private func overlaps(_ range: NSRange, _ others: [NSRange]) -> Bool {
        others.contains { NSIntersectionRange($0, range).length > 0 }
    }

    private func group(_ m: NSTextCheckingResult, _ index: Int, _ n: DPNormalized) -> String? {
        guard index < m.numberOfRanges else { return nil }
        let r = m.range(at: index)
        guard r.location != NSNotFound else { return nil }
        return n.substring(r)?.trimmingCharacters(in: .whitespaces)
    }

    private func intGroup(_ m: NSTextCheckingResult, _ index: Int, _ n: DPNormalized) -> Int? {
        guard let s = group(m, index, n) else { return nil }
        return Int(s)
    }

    /// Junta os trechos casados. Se dia e hora estiverem colados ("sexta às 15h"),
    /// devolve o intervalo inteiro; se estiverem longe um do outro, devolve só o
    /// primeiro — remover o miolo destruiria o título da nota.
    private func mergedOriginalText(_ ranges: [NSRange], _ n: DPNormalized) -> String? {
        let sorted = ranges.sorted { $0.location < $1.location }
        guard let first = sorted.first else { return nil }
        guard sorted.count > 1, let last = sorted.last else { return n.originalSubstring(first) }
        let gap = last.location - (first.location + first.length)
        if gap >= 0 && gap <= 5 {
            let union = NSRange(location: first.location, length: last.location + last.length - first.location)
            return n.originalSubstring(union)
        }
        return n.originalSubstring(first)
    }

    // MARK: - Vocabulário

    private static let weekdayNames: [String: Int] = [
        "domingo": 1, "segunda": 2, "terca": 3, "quarta": 4, "quinta": 5, "sexta": 6, "sabado": 7,
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7
    ]

    private static let strictWeekdayQualifiers: Set<String> = ["proxima", "proximo", "next"]

    private static let monthNames: [String: Int] = [
        "janeiro": 1, "fevereiro": 2, "marco": 3, "abril": 4, "maio": 5, "junho": 6,
        "julho": 7, "agosto": 8, "setembro": 9, "outubro": 10, "novembro": 11, "dezembro": 12,
        "jan": 1, "fev": 2, "mar": 3, "abr": 4, "mai": 5, "jun": 6,
        "jul": 7, "ago": 8, "set": 9, "out": 10, "nov": 11, "dez": 12,
        "january": 1, "february": 2, "march": 3, "april": 4, "may": 5, "june": 6,
        "july": 7, "august": 8, "september": 9, "october": 10, "november": 11, "december": 12,
        "feb": 2, "apr": 4, "aug": 8, "sep": 9, "sept": 9, "oct": 10, "dec": 12
    ]

    /// Períodos do dia → hora canônica.
    private static let dayPartHours: [String: (Int, Int)] = [
        "madrugada": (3, 0), "manha": (9, 0), "meio dia": (12, 0), "tarde": (15, 0),
        "fim da tarde": (18, 0), "final da tarde": (18, 0), "fim de tarde": (18, 0),
        "noite": (20, 0), "cedo": (7, 0),
        "morning": (9, 0), "afternoon": (15, 0), "evening": (18, 0),
        "night": (20, 0), "tonight": (20, 0), "early": (7, 0)
    ]

    private static let numberWords: [String: Int] = [
        "um": 1, "uma": 1, "dois": 2, "duas": 2, "tres": 3, "quatro": 4, "cinco": 5,
        "seis": 6, "sete": 7, "oito": 8, "nove": 9, "dez": 10, "onze": 11, "doze": 12,
        "treze": 13, "catorze": 14, "quatorze": 14, "quinze": 15, "dezesseis": 16,
        "dezessete": 17, "dezoito": 18, "dezenove": 19, "vinte": 20, "trinta": 30,
        "quarenta": 40, "cinquenta": 50,
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "fifteen": 15,
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "a": 1, "an": 1
    ]

    private static func numberValue(_ raw: String) -> Int? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let n = Int(s) { return n }
        return numberWords[s]
    }

    private static func unitValue(_ raw: String) -> RelativeUnit? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("min") || s == "m" { return .minute }
        if s.hasPrefix("hor") || s.hasPrefix("hour") || s.hasPrefix("hr") || s == "h" { return .hour }
        if s.hasPrefix("dia") || s.hasPrefix("day") { return .day }
        if s.hasPrefix("semana") || s.hasPrefix("week") { return .week }
        if s.hasPrefix("mes") || s.hasPrefix("month") { return .month }
        if s.hasPrefix("ano") || s.hasPrefix("year") { return .year }
        return nil
    }

    private static func weekdayValue(_ raw: String) -> Int? {
        var s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        for suffix in ["-feiras", "-feira", " feiras", " feira"] {
            if s.hasSuffix(suffix) { s = String(s.dropLast(suffix.count)); break }
        }
        if let v = weekdayNames[s] { return v }
        if s.hasSuffix("s") { return weekdayNames[String(s.dropLast())] }
        return nil
    }

    private static func monthValue(_ raw: String) -> Int? {
        monthNames[raw.lowercased().trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ".", with: "")]
    }

    /// "e meia" → 30, "e quinze"/"e um quarto" → 15.
    private static func halfOrQuarter(_ raw: String) -> Int? {
        switch raw.lowercased().trimmingCharacters(in: .whitespaces) {
        case "meia", "meio", "half", "trinta": return 30
        case "quinze", "um quarto", "quarter", "fifteen": return 15
        case "quarenta e cinco": return 45
        default: return nil
        }
    }

    private static func applyMeridiem(_ hour: Int, _ meridiem: String) -> Int {
        let isPM = meridiem.lowercased().hasPrefix("p")
        if isPM { return hour < 12 ? hour + 12 : 12 }
        return hour == 12 ? 0 : hour
    }

    // MARK: - Padrões

    private enum Patterns {
        // Fragmentos reutilizados
        static let number = "\\d{1,4}|um|uma|dois|duas|tres|quatro|cinco|seis|sete|oito|nove|dez|onze|doze|treze|catorze|quatorze|quinze|dezesseis|dezessete|dezoito|dezenove|vinte|trinta|quarenta|cinquenta|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fifteen|twenty|thirty|forty|fifty|an|a"
        static let hourWord = "\\d{1,2}|uma|duas|tres|quatro|cinco|seis|sete|oito|nove|dez|onze|doze|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve"
        static let unit = "minutos?|minutes?|mins?|horas?|hours?|hrs?|dias?|days?|semanas?|weeks?|meses|mes|months?|anos?|years?|h|m"
        static let months = "janeiro|fevereiro|marco|abril|maio|junho|julho|agosto|setembro|outubro|novembro|dezembro|january|february|march|april|june|july|august|september|october|november|december|jan|fev|mar|abr|mai|jun|jul|ago|set|out|nov|dez|feb|apr|may|aug|sept|sep|oct|dec"
        static let weekdays = "domingos?|segundas?(?:[-\\s]feiras?)?|tercas?(?:[-\\s]feiras?)?|quartas?(?:[-\\s]feiras?)?|quintas?(?:[-\\s]feiras?)?|sextas?(?:[-\\s]feiras?)?|sabados?|sundays?|mondays?|tuesdays?|wednesdays?|thursdays?|fridays?|saturdays?"
        static let halfSuffix = "(?:\\s+e\\s+(meia|meio|quinze|um quarto|trinta))?"
        static let timePrefix = "(?:\\b(?:as|a|ao|at|por volta das|por volta de|volta das|around|pelas)\\s+)?"
        static let relPrefix = "(?:daqui\\s+a|daqui|dentro\\s+de|apos|em|in|within|after)\\s+"
        static let durPrefix = "(?<!dentro\\s)(?<!depois\\s)(?<!antes\\s)(?<!daqui\\s)(?<!alem\\s)\\b(?:por|durante|de|dura|leva|for|during|lasting)\\s+"

        // Relativos
        static let relativeWithPrefix = "\\b\(relPrefix)(\(number))\\s*(\(unit))\\b"
        static let relativeBareMinutes = "\\b(\\d{1,3})\\s*(minutos?|minutes?|mins?|min)\\b"
        static let hourAndHalf = "\\b(?:\(relPrefix))?(?:uma\\s+)?horas?\\s+e\\s+meia\\b"
        static let halfHour = "\\b(?:\(relPrefix))?(?:meia\\s+horas?|half\\s+an?\\s+hour)\\b"

        // Datas de calendário
        static let isoDate = "\\b(\\d{4})-(\\d{1,2})-(\\d{1,2})\\b"
        static let numericDateYear = "\\b(?:dia\\s+)?(\\d{1,2})[/-](\\d{1,2})[/-](\\d{2,4})\\b"
        static let numericDate = "\\b(?:dia\\s+)?(\\d{1,2})[/-](\\d{1,2})\\b(?![/-]\\d)"
        static let ptMonthDate = "\\b(?:dia\\s+)?(\\d{1,2})\\s+de\\s+(\(months))\\b(?:\\s+de\\s+(\\d{4}))?"
        static let enMonthFirst = "\\b(\(months))\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?\\b(?:\\s*,?\\s*(\\d{4}))?"
        static let enDayFirst = "\\b(\\d{1,2})(?:st|nd|rd|th)?\\s+(?:of\\s+)?(\(months))\\b(?:\\s*,?\\s*(\\d{4}))?"
        static let dayOfMonth = "\\bdia\\s+(\\d{1,2})\\b(?![/-]\\d)"

        // Palavras-chave de dia
        static let dayAfterTomorrow = "\\b(?:depois\\s+de\\s+amanha|dia\\s+depois\\s+de\\s+amanha|day\\s+after\\s+tomorrow)\\b"
        static let dayBeforeYesterday = "\\b(?:anteontem|antes\\s+de\\s+ontem|day\\s+before\\s+yesterday)\\b"
        static let tomorrow = "\\b(?:amanha|tomorrow)\\b"
        static let yesterday = "\\b(?:ontem|yesterday)\\b"
        // "tonight"/"esta noite" ficam de fora de propósito: são tratados como
        // período do dia (20h) e o dia sai do contexto (hoje por padrão).
        static let today = "\\b(?:hoje|today)\\b"
        static let weekend = "\\b(?:fim\\s+de\\s+semana|final\\s+de\\s+semana|fds|weekend|this\\s+weekend)\\b"
        static let endOfMonth = "\\b(?:fim\\s+do\\s+mes|final\\s+do\\s+mes|end\\s+of\\s+(?:the\\s+)?month)\\b"
        static let startOfMonth = "\\b(?:inicio\\s+do\\s+mes|comeco\\s+do\\s+mes|primeiro\\s+dia\\s+do\\s+mes|beginning\\s+of\\s+(?:the\\s+)?month|start\\s+of\\s+(?:the\\s+)?month)\\b"
        static let nextWeek = "\\b(?:(?:na\\s+|a\\s+)?proxima\\s+semana|semana\\s+que\\s+vem|next\\s+week)\\b"
        static let nextMonth = "\\b(?:(?:no\\s+|o\\s+)?proximo\\s+mes|mes\\s+que\\s+vem|next\\s+month)\\b"
        static let nextYear = "\\b(?:(?:no\\s+|o\\s+)?proximo\\s+ano|ano\\s+que\\s+vem|next\\s+year)\\b"
        static let weekday = "\\b(?:(proxima|proximo|nesta|neste|esta|este|essa|esse|na|no|next|this|coming|on)\\s+)?(\(weekdays))\\b(\\s+que\\s+vem)?"

        // Horas
        static let minutesTo = "\\b(\(number))\\s+(?:para|pras|pra)\\s+(?:as\\s+|a\\s+)?(\(hourWord))\\b"
        static let noon = "\\bmeio[-\\s]?dia\\b\(halfSuffix)"
        static let midnight = "\\b(?:meia[-\\s]?noite|midnight)\\b\(halfSuffix)"
        static let clockMeridiem = "\\b(\\d{1,2})[:h](\\d{2})\\s*(am|pm|a\\.m\\.|p\\.m\\.)\\b"
        static let clock = "\(timePrefix)\\b(\\d{1,2})\\s*[:h]\\s*(\\d{2})\\b"
        static let meridiem = "\\b(\\d{1,2})\\s*(am|pm|a\\.m\\.|p\\.m\\.)\\b"
        static let hourWithDayPart = "\(timePrefix)\\b(\\d{1,2})\(halfSuffix)\\s*(?:da|de|do|in the|at)\\s+(manha|tarde|noite|madrugada|morning|afternoon|evening|night)\\b"
        static let hourWithH = "\(timePrefix)\\b(\\d{1,2})\\s*h\\b(?!\\d)\(halfSuffix)"
        static let hourWithWord = "\\b(?:as|a|ao|at|pelas)\\s+(\\d{1,2})\\s*(?:horas?|hours?|o'?clock)\\b\(halfSuffix)"
        static let bareHour = "\\b(?:as|at)\\s+(\\d{1,2})\\b(?![:h/-]?\\d)\(halfSuffix)"
        static let dayPartWithPrefix = "\\b(?:de|da|do|pela|pelas|na|no|a|as|ao|esta|essa|nesta|neste|this|in the|at|by)\\s+(fim da tarde|final da tarde|fim de tarde|madrugada|manha|tarde|noite|cedo|morning|afternoon|evening|night)\\b"
        static let dayPartBare = "\\b(fim da tarde|final da tarde|fim de tarde|madrugada|manha|tarde|noite|cedo|tonight|morning|afternoon|evening|night)\\b"

        // Durações
        static let durationHM = "\(durPrefix)(\\d{1,2})\\s*h\\s*(\\d{2})\\b"
        static let durationHourAndHalf = "\(durPrefix)(?:uma?\\s+)?horas?\\s+e\\s+meia\\b"
        static let durationHalfHour = "\(durPrefix)(?:meia\\s+horas?|half\\s+an?\\s+hour)\\b"
        static let durationGeneric = "\(durPrefix)(?:cerca\\s+de\\s+|about\\s+|uns\\s+|umas\\s+)?(\(number))\\s*(\(unit))\\b\(halfSuffix)"
    }
}

// MARK: - RecurrenceParser
//
// Vive dentro de DateParser.swift por contrato. Só reconhece o que é seguro:
// frases sem gatilho de repetição devolvem nil e a nota fica sem recorrência.

enum RecurrenceParser {

    static func parse(_ text: String) -> RecurrenceSpec? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let n = normalize(trimmed)

        // A ordem é do mais específico para o mais genérico.
        if let spec = matchWeekdayRange(n) { return spec }
        if let spec = matchBusinessDays(n) { return spec }
        if let spec = matchInterval(n) { return spec }
        if let spec = matchMonthlyDay(n) { return spec }
        if let spec = matchWeekdayList(n) { return spec }
        if let spec = matchSimpleFrequency(n) { return spec }
        return nil
    }

    // MARK: Regras

    /// "de segunda a sexta", "monday to friday"
    private static func matchWeekdayRange(_ n: String) -> RecurrenceSpec? {
        let pattern = "\\b(?:de\\s+|from\\s+)?(\(weekdayAlternation))\\s+(?:a|ate|as|to|through|till|until)\\s+(?:a\\s+|as\\s+)?(\(weekdayAlternation))\\b"
        guard let m = firstMatch(pattern, n),
              let startName = group(m, 1, n), let start = weekdayValue(startName),
              let endName = group(m, 2, n), let end = weekdayValue(endName) else { return nil }
        var days: [Int] = []
        var cursor = start
        for _ in 0..<7 {
            days.append(cursor)
            if cursor == end { break }
            cursor = cursor % 7 + 1
        }
        guard days.contains(end) else { return nil }
        return RecurrenceSpec(frequency: .weekly, interval: 1, weekdays: days.sorted())
    }

    /// "todo dia útil", "every weekday"
    private static func matchBusinessDays(_ n: String) -> RecurrenceSpec? {
        let pattern = "\\b(?:todo\\s+dia\\s+util|todos\\s+os\\s+dias\\s+uteis|dias\\s+uteis|em\\s+dias\\s+uteis|every\\s+weekday|weekdays\\s+only|on\\s+weekdays)\\b"
        guard firstMatch(pattern, n) != nil else { return nil }
        return RecurrenceSpec(frequency: .weekly, interval: 1, weekdays: [2, 3, 4, 5, 6])
    }

    /// "a cada 2 semanas", "every 3 days", "de 2 em 2 dias", "quinzenalmente"
    private static func matchInterval(_ n: String) -> RecurrenceSpec? {
        if firstMatch("\\b(?:quinzenal(?:mente)?|a\\s+cada\\s+quinzena|every\\s+other\\s+week)\\b", n) != nil {
            return RecurrenceSpec(frequency: .weekly, interval: 2, weekdays: weekdaysIn(n))
        }
        if firstMatch("\\b(?:every\\s+other\\s+day|dia\\s+sim,?\\s+dia\\s+nao)\\b", n) != nil {
            return RecurrenceSpec(frequency: .daily, interval: 2)
        }
        // "de 2 em 2 dias" — o "de" solto não entra na regra genérica porque
        // "reunião de 2 dias" NÃO é recorrência.
        let numbers = "\\d{1,3}|dois|duas|tres|quatro|cinco|seis|sete|oito|nove|dez|doze|two|three|four|five|six|seven|eight|nine|ten|twelve"
        let units = "dias?|days?|semanas?|weeks?|meses|mes|months?|anos?|years?"
        let pattern = "\\b(?:a\\s+cada\\s+|cada\\s+|every\\s+|de\\s+(?=\\d{1,3}\\s+em\\s+))(\(numbers))\\s*(?:em\\s+\\d{1,3}\\s*)?(\(units))\\b"
        guard let m = firstMatch(pattern, n),
              let rawAmount = group(m, 1, n), let amount = numberValue(rawAmount),
              let rawUnit = group(m, 2, n), amount > 0 else { return nil }
        let unit = rawUnit.lowercased()
        if unit.hasPrefix("dia") || unit.hasPrefix("day") {
            return RecurrenceSpec(frequency: .daily, interval: amount)
        }
        if unit.hasPrefix("semana") || unit.hasPrefix("week") {
            return RecurrenceSpec(frequency: .weekly, interval: amount, weekdays: weekdaysIn(n))
        }
        if unit.hasPrefix("mes") || unit.hasPrefix("month") {
            return RecurrenceSpec(frequency: .monthly, interval: amount)
        }
        if unit.hasPrefix("ano") || unit.hasPrefix("year") {
            return RecurrenceSpec(frequency: .yearly, interval: amount)
        }
        return nil
    }

    /// "todo dia 15", "todo mês no dia 10", "monthly on the 5th"
    private static func matchMonthlyDay(_ n: String) -> RecurrenceSpec? {
        let pattern = "\\b(?:todo|todos\\s+os|every|all)\\s+(?:mes\\s+(?:no\\s+)?)?dias?\\s+(\\d{1,2})\\b"
        guard let m = firstMatch(pattern, n),
              let raw = group(m, 1, n), let day = Int(raw), (1...31).contains(day) else { return nil }
        return RecurrenceSpec(frequency: .monthly, interval: 1, weekdays: [], dayOfMonth: day)
    }

    /// "toda segunda", "às segundas e quartas", "every friday"
    private static func matchWeekdayList(_ n: String) -> RecurrenceSpec? {
        let pattern = "\\b(?:toda|todo|todas\\s+as|todos\\s+os|as|nas|aos|every|on)\\s+((?:\(weekdayAlternation))(?:\\s*(?:,|e|and)\\s*(?:\(weekdayAlternation)))*)\\b"
        guard let m = firstMatch(pattern, n), let list = group(m, 1, n) else { return nil }
        let days = weekdaysIn(list)
        guard !days.isEmpty else { return nil }
        return RecurrenceSpec(frequency: .weekly, interval: 1, weekdays: days)
    }

    /// "todo dia", "toda semana", "todo mês", "todo ano", "daily", "weekly"
    private static func matchSimpleFrequency(_ n: String) -> RecurrenceSpec? {
        let table: [(String, RecurrenceFrequency)] = [
            ("\\b(?:todo\\s+dia|todos\\s+os\\s+dias|diariamente|diario|every\\s+day|everyday|daily)\\b", .daily),
            ("\\b(?:toda\\s+semana|todas\\s+as\\s+semanas|semanalmente|semanal|every\\s+week|weekly)\\b", .weekly),
            ("\\b(?:todo\\s+mes|todos\\s+os\\s+meses|mensalmente|mensal|every\\s+month|monthly)\\b", .monthly),
            ("\\b(?:todo\\s+ano|todos\\s+os\\s+anos|anualmente|anual|every\\s+year|yearly|annually)\\b", .yearly)
        ]
        for (pattern, freq) in table where firstMatch(pattern, n) != nil {
            let days = freq == .weekly ? weekdaysIn(n) : []
            return RecurrenceSpec(frequency: freq, interval: 1, weekdays: days)
        }
        return nil
    }

    // MARK: Helpers

    private static let weekdayAlternation = "domingos?|segundas?(?:[-\\s]feiras?)?|tercas?(?:[-\\s]feiras?)?|quartas?(?:[-\\s]feiras?)?|quintas?(?:[-\\s]feiras?)?|sextas?(?:[-\\s]feiras?)?|sabados?|sundays?|mondays?|tuesdays?|wednesdays?|thursdays?|fridays?|saturdays?"

    private static let weekdayNames: [String: Int] = [
        "domingo": 1, "segunda": 2, "terca": 3, "quarta": 4, "quinta": 5, "sexta": 6, "sabado": 7,
        "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7
    ]

    private static let numberWords: [String: Int] = [
        "dois": 2, "duas": 2, "tres": 3, "quatro": 4, "cinco": 5, "seis": 6, "sete": 7,
        "oito": 8, "nove": 9, "dez": 10, "doze": 12,
        "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7,
        "eight": 8, "nine": 9, "ten": 10, "twelve": 12
    ]

    private static func normalize(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func numberValue(_ raw: String) -> Int? {
        let s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        if let n = Int(s) { return n }
        return numberWords[s]
    }

    private static func weekdayValue(_ raw: String) -> Int? {
        var s = raw.lowercased().trimmingCharacters(in: .whitespaces)
        for suffix in ["-feiras", "-feira", " feiras", " feira"] {
            if s.hasSuffix(suffix) { s = String(s.dropLast(suffix.count)); break }
        }
        if let v = weekdayNames[s] { return v }
        if s.hasSuffix("s") { return weekdayNames[String(s.dropLast())] }
        return nil
    }

    /// Todos os dias da semana citados no trecho, sem repetição e ordenados.
    private static func weekdaysIn(_ text: String) -> [Int] {
        guard let re = DPRegexCache.get("\\b(\(weekdayAlternation))\\b") else { return [] }
        let ns = text as NSString
        var found: [Int] = []
        for m in re.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length)) {
            let r = m.range(at: 1)
            guard r.location != NSNotFound else { continue }
            guard let v = weekdayValue(ns.substring(with: r)) else { continue }
            if !found.contains(v) { found.append(v) }
        }
        return found.sorted()
    }

    private static func firstMatch(_ pattern: String, _ text: String) -> NSTextCheckingResult? {
        guard let re = DPRegexCache.get(pattern) else { return nil }
        let ns = text as NSString
        return re.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length))
    }

    private static func group(_ m: NSTextCheckingResult, _ index: Int, _ text: String) -> String? {
        guard index < m.numberOfRanges else { return nil }
        let r = m.range(at: index)
        guard r.location != NSNotFound else { return nil }
        return (text as NSString).substring(with: r).trimmingCharacters(in: .whitespaces)
    }
}
