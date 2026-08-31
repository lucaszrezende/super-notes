import Foundation

/// Bateria de autoteste do app, acionada por `SuperNotes --self-test`.
///
/// Tudo aqui é determinístico: a data-base é fixa (terça, 10/03/2026 14:00, em
/// America/Sao_Paulo, calendário gregoriano) para que qualquer regressão no
/// parser apareça como falha em vez de "funcionou na minha máquina".
enum SelfTest {

    /// Roda a bateria, imprime o resultado e devolve o número de falhas.
    static func run() -> Int {
        let started = Date()
        let runner = Runner()

        print("Super Notes — autoteste")
        print("Base fixa: terça-feira, 2026-03-10 14:00 (America/Sao_Paulo)")

        guard let fixture = Fixture() else {
            print("✗ não foi possível montar o calendário/data-base do teste")
            Log.error("autoteste abortado: calendário de teste inválido", category: "selftest")
            return 1
        }

        testDayKeywordsPT(runner, fixture)
        testTimesPT(runner, fixture)
        testCalendarDates(runner, fixture)
        testWeeksAndMonthEdges(runner, fixture)
        testWeekdays(runner, fixture)
        testRelatives(runner, fixture)
        testEnglish(runner, fixture)
        testSentencesAndMatchedText(runner, fixture)
        testResolveDateSpec(runner, fixture)
        testDurations(runner, fixture)
        testRecurrenceParsing(runner, fixture)
        testRRule(runner)
        testSyncHash(runner)
        testSettingsDecoding(runner)
        testLocationSanitization(runner)

        let elapsed = Date().timeIntervalSince(started)
        print("")
        print("──────────────────────────────────────────────")
        print(String(format: "Total: %d · ✓ %d · ✗ %d · %.0f ms",
                     runner.total, runner.passed, runner.failed, elapsed * 1000))
        print(runner.failed == 0 ? "Tudo certo." : "\(runner.failed) falha(s).")

        Log.info("autoteste: \(runner.passed)/\(runner.total) ok, \(runner.failed) falha(s)", category: "selftest")
        return runner.failed
    }

    // MARK: - Infraestrutura

    /// Acumulador de resultados. Classe para poder ser passada às seções sem `inout`.
    private final class Runner {
        private(set) var passed = 0
        private(set) var failed = 0
        var total: Int { passed + failed }

        func section(_ name: String) {
            print("")
            print("── \(name)")
        }

        func check(_ label: String, _ ok: Bool, expected: String, actual: String) {
            if ok {
                passed += 1
                print("  ✓ \(label)")
            } else {
                failed += 1
                print("  ✗ \(label) — esperado «\(expected)», obtido «\(actual)»")
            }
        }

        func equal<T: Equatable>(_ label: String, _ actual: T, _ expected: T) {
            check(label, actual == expected, expected: "\(expected)", actual: "\(actual)")
        }

        func isTrue(_ label: String, _ value: Bool) {
            check(label, value, expected: "true", actual: "\(value)")
        }

        func isFalse(_ label: String, _ value: Bool) {
            check(label, !value, expected: "false", actual: "\(value)")
        }
    }

    /// Calendário, data-base e parser fixos do teste.
    private struct Fixture {
        let calendar: Calendar
        let now: Date
        let parser: DateParser
        let formatter: DateFormatter

        init?() {
            var cal = Calendar(identifier: .gregorian)
            // Fuso fixo: sem isso o teste falharia em máquinas com outro TZ.
            guard let zone = TimeZone(identifier: "America/Sao_Paulo") ?? TimeZone(secondsFromGMT: -10800) else {
                return nil
            }
            cal.timeZone = zone
            cal.locale = Locale(identifier: "en_US_POSIX")

            var comps = DateComponents()
            comps.year = 2026; comps.month = 3; comps.day = 10
            comps.hour = 14; comps.minute = 0; comps.second = 0
            guard let base = cal.date(from: comps) else { return nil }
            // Sanidade: 2026-03-10 precisa mesmo ser uma terça (weekday 3).
            guard cal.component(.weekday, from: base) == 3 else { return nil }

            let df = DateFormatter()
            df.calendar = cal
            df.timeZone = zone
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyy-MM-dd HH:mm"

            self.calendar = cal
            self.now = base
            self.formatter = df
            self.parser = DateParser(now: base, calendar: cal, defaultHour: 9, defaultMinute: 0)
        }

        /// Data resolvida como texto comparável, ou "nil".
        func parsed(_ text: String) -> String {
            guard let r = parser.parse(text) else { return "nil" }
            return formatter.string(from: r.date)
        }

        func resolved(_ spec: DateSpec) -> String {
            guard let r = parser.resolve(spec) else { return "nil" }
            return formatter.string(from: r.date)
        }
    }

    // MARK: - DateParser · palavras de dia (PT)

    private static func testDayKeywordsPT(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · dias em português")
        r.equal("hoje", f.parsed("hoje"), "2026-03-10 09:00")
        r.equal("amanhã", f.parsed("amanhã"), "2026-03-11 09:00")
        r.equal("depois de amanhã", f.parsed("depois de amanhã"), "2026-03-12 09:00")
        r.equal("ontem", f.parsed("ontem"), "2026-03-09 09:00")
        r.equal("anteontem", f.parsed("anteontem"), "2026-03-08 09:00")
        r.equal("HOJE (caixa alta)", f.parsed("HOJE"), "2026-03-10 09:00")
        r.equal("amanha (sem acento)", f.parsed("amanha"), "2026-03-11 09:00")
        r.equal("hoje à noite", f.parsed("hoje à noite"), "2026-03-10 20:00")
        r.equal("amanhã de manhã", f.parsed("amanhã de manhã"), "2026-03-11 09:00")
        r.equal("amanhã à tarde", f.parsed("amanhã à tarde"), "2026-03-11 15:00")
        r.equal("amanhã à noite", f.parsed("amanhã à noite"), "2026-03-11 20:00")
        r.equal("amanhã cedo", f.parsed("amanhã cedo"), "2026-03-11 07:00")
        r.equal("esta tarde", f.parsed("esta tarde"), "2026-03-10 15:00")
        // 9h de hoje já passou às 14h → joga para amanhã.
        r.equal("de manhã (hora passada → amanhã)", f.parsed("de manhã"), "2026-03-11 09:00")
        r.equal("de madrugada", f.parsed("de madrugada"), "2026-03-11 03:00")
        r.equal("texto sem data", f.parsed("comprar leite no mercado"), "nil")
        r.equal("texto vazio", f.parsed("   "), "nil")

        // Flags de dia inteiro: só data ⇒ isAllDay, sem hora explícita.
        if let hoje = f.parser.parse("hoje") {
            r.isTrue("hoje · isAllDay", hoje.isAllDay)
            r.isFalse("hoje · hadExplicitTime", hoje.hadExplicitTime)
        } else {
            r.check("hoje · flags", false, expected: "Resolved", actual: "nil")
        }
        if let noite = f.parser.parse("hoje à noite") {
            r.isFalse("hoje à noite · isAllDay", noite.isAllDay)
            r.isTrue("hoje à noite · hadExplicitTime", noite.hadExplicitTime)
        } else {
            r.check("hoje à noite · flags", false, expected: "Resolved", actual: "nil")
        }
    }

    // MARK: - DateParser · horas

    private static func testTimesPT(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · horas")
        r.equal("às 15h", f.parsed("às 15h"), "2026-03-10 15:00")
        r.equal("às 15:30", f.parsed("às 15:30"), "2026-03-10 15:30")
        r.equal("15h30", f.parsed("15h30"), "2026-03-10 15:30")
        r.equal("as 16 horas", f.parsed("as 16 horas"), "2026-03-10 16:00")
        r.equal("3 da tarde", f.parsed("3 da tarde"), "2026-03-10 15:00")
        r.equal("9 da manhã (já passou)", f.parsed("9 da manhã"), "2026-03-11 09:00")
        r.equal("8 da noite", f.parsed("8 da noite"), "2026-03-10 20:00")
        r.equal("8pm", f.parsed("8pm"), "2026-03-10 20:00")
        r.equal("8 pm", f.parsed("8 pm"), "2026-03-10 20:00")
        r.equal("at 8 (12h ambíguo → 20h)", f.parsed("at 8"), "2026-03-10 20:00")
        r.equal("meio-dia", f.parsed("meio-dia"), "2026-03-11 12:00")
        r.equal("meio dia e meia", f.parsed("meio dia e meia"), "2026-03-11 12:30")
        r.equal("meia-noite", f.parsed("meia-noite"), "2026-03-11 00:00")
        r.equal("quinze para as três", f.parsed("quinze para as três"), "2026-03-10 14:45")
        r.equal("às 23h", f.parsed("às 23h"), "2026-03-10 23:00")
        r.equal("à noite", f.parsed("à noite"), "2026-03-10 20:00")
        r.equal("fim da tarde", f.parsed("no fim da tarde"), "2026-03-10 18:00")
        // Com dia fixado, 1h–6h sem período vira tarde ("amanhã às 3" = 15h).
        r.equal("amanhã às 3", f.parsed("amanhã às 3"), "2026-03-11 15:00")
        r.equal("amanhã às 8 (mantém literal)", f.parsed("amanhã às 8"), "2026-03-11 08:00")
    }

    // MARK: - DateParser · datas de calendário

    private static func testCalendarDates(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · datas de calendário")
        r.equal("dia 15", f.parsed("dia 15"), "2026-03-15 09:00")
        r.equal("dia 3 (já passou → mês seguinte)", f.parsed("dia 3"), "2026-04-03 09:00")
        r.equal("15/03", f.parsed("15/03"), "2026-03-15 09:00")
        r.equal("15/03/2027", f.parsed("15/03/2027"), "2027-03-15 09:00")
        r.equal("2027-03-15 (ISO)", f.parsed("2027-03-15"), "2027-03-15 09:00")
        r.equal("3 de março (já passou → 2027)", f.parsed("3 de março"), "2027-03-03 09:00")
        r.equal("15 de março", f.parsed("15 de março"), "2026-03-15 09:00")
        r.equal("15 de março de 2027", f.parsed("15 de março de 2027"), "2027-03-15 09:00")
        r.equal("30 de abril", f.parsed("30 de abril"), "2026-04-30 09:00")
        r.equal("March 15", f.parsed("March 15"), "2026-03-15 09:00")
        r.equal("Mar 15", f.parsed("Mar 15"), "2026-03-15 09:00")
        r.equal("15/03 com hora", f.parsed("15/03 às 18h"), "2026-03-15 18:00")
        // Data impossível não vira data silenciosamente.
        r.equal("31/02 (inválida)", f.parsed("31/02"), "nil")
    }

    // MARK: - DateParser · semanas, meses, bordas

    private static func testWeeksAndMonthEdges(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · semanas, meses e bordas")
        r.equal("semana que vem", f.parsed("semana que vem"), "2026-03-17 09:00")
        r.equal("próxima semana", f.parsed("próxima semana"), "2026-03-17 09:00")
        r.equal("mês que vem", f.parsed("mês que vem"), "2026-04-10 09:00")
        r.equal("ano que vem", f.parsed("ano que vem"), "2027-03-10 09:00")
        r.equal("fim de semana (sábado)", f.parsed("fim de semana"), "2026-03-14 09:00")
        r.equal("fim do mês (último dia)", f.parsed("fim do mês"), "2026-03-31 09:00")
        r.equal("início do mês", f.parsed("início do mês"), "2026-04-01 09:00")
        r.equal("fim de semana à noite", f.parsed("fim de semana à noite"), "2026-03-14 20:00")
    }

    // MARK: - DateParser · dias da semana

    private static func testWeekdays(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · dias da semana")
        r.equal("sexta", f.parsed("sexta"), "2026-03-13 09:00")
        r.equal("sexta-feira", f.parsed("sexta-feira"), "2026-03-13 09:00")
        r.equal("na sexta", f.parsed("na sexta"), "2026-03-13 09:00")
        r.equal("segunda", f.parsed("segunda"), "2026-03-16 09:00")
        r.equal("domingo", f.parsed("domingo"), "2026-03-15 09:00")
        r.equal("sábado que vem", f.parsed("sábado que vem"), "2026-03-14 09:00")
        // Hoje é terça: sem qualificador e com a hora padrão já passada → semana seguinte.
        r.equal("terça (hoje, 9h já passou)", f.parsed("terça"), "2026-03-17 09:00")
        // Hoje conta quando a hora ainda não passou.
        r.equal("terça às 20h (hoje conta)", f.parsed("terça às 20h"), "2026-03-10 20:00")
        // Regra explícita do contrato.
        r.equal("próxima terça (numa terça)", f.parsed("próxima terça"), "2026-03-17 09:00")
        r.equal("terça que vem", f.parsed("terça que vem"), "2026-03-17 09:00")
        r.equal("quarta de manhã", f.parsed("quarta de manhã"), "2026-03-11 09:00")
        r.equal("no sábado de manhã", f.parsed("no sábado de manhã"), "2026-03-14 09:00")
    }

    // MARK: - DateParser · relativos

    private static func testRelatives(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · expressões relativas")
        r.equal("daqui a 30 minutos", f.parsed("daqui a 30 minutos"), "2026-03-10 14:30")
        r.equal("em 5 minutos", f.parsed("em 5 minutos"), "2026-03-10 14:05")
        r.equal("em 2 horas", f.parsed("em 2 horas"), "2026-03-10 16:00")
        r.equal("daqui a uma hora", f.parsed("daqui a uma hora"), "2026-03-10 15:00")
        r.equal("10 min", f.parsed("10 min"), "2026-03-10 14:10")
        r.equal("meia hora", f.parsed("meia hora"), "2026-03-10 14:30")
        r.equal("uma hora e meia", f.parsed("uma hora e meia"), "2026-03-10 15:30")
        r.equal("daqui a 3 dias", f.parsed("daqui a 3 dias"), "2026-03-13 09:00")
        r.equal("daqui a 2 semanas", f.parsed("daqui a 2 semanas"), "2026-03-24 09:00")
        r.equal("daqui a um mês", f.parsed("daqui a um mês"), "2026-04-10 09:00")
        r.equal("daqui a 2 anos", f.parsed("daqui a 2 anos"), "2028-03-10 09:00")
        if let inst = f.parser.parse("daqui a 30 minutos") {
            r.isFalse("relativo em minutos · isAllDay", inst.isAllDay)
            r.isTrue("relativo em minutos · hadExplicitTime", inst.hadExplicitTime)
        } else {
            r.check("relativo em minutos · flags", false, expected: "Resolved", actual: "nil")
        }
    }

    // MARK: - DateParser · inglês

    private static func testEnglish(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · inglês")
        r.equal("today", f.parsed("today"), "2026-03-10 09:00")
        r.equal("tomorrow", f.parsed("tomorrow"), "2026-03-11 09:00")
        r.equal("yesterday", f.parsed("yesterday"), "2026-03-09 09:00")
        r.equal("tonight", f.parsed("tonight"), "2026-03-10 20:00")
        r.equal("tomorrow morning", f.parsed("tomorrow morning"), "2026-03-11 09:00")
        r.equal("tomorrow at 10", f.parsed("tomorrow at 10"), "2026-03-11 10:00")
        r.equal("today at 6pm", f.parsed("today at 6pm"), "2026-03-10 18:00")
        r.equal("next week", f.parsed("next week"), "2026-03-17 09:00")
        r.equal("next month", f.parsed("next month"), "2026-04-10 09:00")
        r.equal("next monday", f.parsed("next monday"), "2026-03-16 09:00")
        r.equal("friday", f.parsed("friday"), "2026-03-13 09:00")
        r.equal("weekend", f.parsed("weekend"), "2026-03-14 09:00")
        r.equal("in 3 hours", f.parsed("in 3 hours"), "2026-03-10 17:00")
        r.equal("in 45 minutes", f.parsed("in 45 minutes"), "2026-03-10 14:45")
        r.equal("in 2 days", f.parsed("in 2 days"), "2026-03-12 09:00")
    }

    // MARK: - DateParser · frases completas e matchedText

    private static func testSentencesAndMatchedText(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · frases completas e matchedText")
        r.equal("frase com dia e hora",
                f.parsed("ligar para o dentista na sexta às 15h"), "2026-03-13 15:00")
        r.equal("frase com duração antes da hora",
                f.parsed("reunião de 2 horas amanhã às 3"), "2026-03-11 15:00")
        r.equal("frase com data numérica",
                f.parsed("consulta 12/12/2026 às 8h"), "2026-12-12 08:00")
        r.equal("frase com dia do mês",
                f.parsed("me lembra de pagar a conta dia 20"), "2026-03-20 09:00")

        // matchedText devolve o trecho ORIGINAL (com acento e caixa) para o
        // extractor conseguir removê-lo do título.
        r.equal("matchedText · dia + hora coladas",
                f.parser.parse("ligar para o dentista na sexta às 15h")?.matchedText ?? "nil",
                "na sexta às 15h")
        r.equal("matchedText · preserva acentuação",
                f.parser.parse("Reunião AMANHÃ de manhã")?.matchedText ?? "nil",
                "AMANHÃ de manhã")
        r.equal("matchedText · relativo",
                f.parser.parse("me avisa daqui a 30 minutos")?.matchedText ?? "nil",
                "daqui a 30 minutos")
        r.equal("matchedText · ausente sem data",
                f.parser.parse("comprar leite")?.matchedText ?? "nil", "nil")
    }

    // MARK: - DateParser · resolve(DateSpec)

    private static func testResolveDateSpec(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · resolve(DateSpec)")
        r.equal("kind .none", f.resolved(DateSpec(kind: .none)), "nil")
        r.equal("absolute vazio", f.resolved(DateSpec(kind: .absolute)), "nil")
        r.equal("absolute só data",
                f.resolved(DateSpec(kind: .absolute, date: "2026-03-20")), "2026-03-20 09:00")
        r.equal("absolute data + hora",
                f.resolved(DateSpec(kind: .absolute, date: "2026-03-20", time: "16:45")),
                "2026-03-20 16:45")
        r.equal("absolute só hora futura",
                f.resolved(DateSpec(kind: .absolute, time: "18:00")), "2026-03-10 18:00")
        r.equal("absolute só hora passada → amanhã",
                f.resolved(DateSpec(kind: .absolute, time: "08:00")), "2026-03-11 08:00")
        r.equal("absolute com data inválida",
                f.resolved(DateSpec(kind: .absolute, date: "não-é-data")), "nil")
        // Aritmética de calendário: mês/ano nunca viram "N segundos".
        r.equal("relative 2 horas",
                f.resolved(DateSpec(kind: .relative, amount: 2, unit: .hour)), "2026-03-10 16:00")
        r.equal("relative 3 dias",
                f.resolved(DateSpec(kind: .relative, amount: 3, unit: .day)), "2026-03-13 09:00")
        r.equal("relative 1 mês",
                f.resolved(DateSpec(kind: .relative, amount: 1, unit: .month)), "2026-04-10 09:00")
        r.equal("relative 1 ano",
                f.resolved(DateSpec(kind: .relative, amount: 1, unit: .year)), "2027-03-10 09:00")
        r.equal("relative incompleto",
                f.resolved(DateSpec(kind: .relative, amount: 5)), "nil")
        r.equal("phrase delega ao parse",
                f.resolved(DateSpec(kind: .phrase, phrase: "amanhã às 9")), "2026-03-11 09:00")
        r.equal("phrase vazia", f.resolved(DateSpec(kind: .phrase, phrase: "   ")), "nil")

        // ── Casos vindos de falha OBSERVADA do qwen3:4b (não hipotéticos).
        // Medidos em 2026-08-31 chamando o modelo real via Ollama com JSON Schema.
        // O modelo declara um kind estruturado e não preenche os campos; sem o
        // fallback para `phrase` o lembrete perderia a hora em silêncio.
        r.equal("F1 · relative sem amount/unit cai na frase",
                f.resolved(DateSpec(kind: .relative, phrase: "daqui a duas horas")),
                "2026-03-10 16:00")
        r.equal("F1 · relative sem unit mas com frase",
                f.resolved(DateSpec(kind: .relative, amount: 2, phrase: "daqui a 2 horas")),
                "2026-03-10 16:00")
        r.equal("F1 · absolute sem date/time cai na frase",
                f.resolved(DateSpec(kind: .absolute, phrase: "amanhã às 10h")),
                "2026-03-11 10:00")
        // F2: o modelo joga a frase inteira em `phrase` mesmo sem menção de tempo.
        // Inventar data a partir disso é pior que não ter data.
        r.equal("F2 · frase sem tempo (lista de compras)",
                f.resolved(DateSpec(kind: .phrase,
                                    phrase: "comprar leite, pão, ovos e café no mercado")),
                "nil")
        r.equal("F2 · frase sem tempo (nota)",
                f.resolved(DateSpec(kind: .phrase,
                                    phrase: "anota aí que a ideia do aplicativo é usar transcrição local")),
                "nil")
        r.equal("F2 · frase sem tempo (kind relative mentiroso)",
                f.resolved(DateSpec(kind: .relative, phrase: "ligar para o contador")),
                "nil")

        // F3: o modelo devolve a expressão de tempo COM a sobra do comando de
        // alarme colada. A primeira expressão precisa vencer — se "meia hora"
        // sobrescrever "às três da tarde", o lembrete vai para o horário errado.
        r.equal("F3 · alarme colado na frase não sobrescreve a hora",
                f.resolved(DateSpec(kind: .phrase,
                                    phrase: "quinta que vem às três da tarde e avisa meia hora antes")),
                "2026-03-12 15:00")
        r.equal("F3 · frase limpa (referência)",
                f.resolved(DateSpec(kind: .phrase, phrase: "quinta que vem às três da tarde")),
                "2026-03-12 15:00")
        // A frase completa e a frase limpa TÊM que dar o mesmo resultado.
        r.equal("F3 · com e sem sobra de alarme coincidem",
                f.resolved(DateSpec(kind: .phrase,
                                    phrase: "quinta que vem às três da tarde e avisa meia hora antes")),
                f.resolved(DateSpec(kind: .phrase, phrase: "quinta que vem às três da tarde")))
        // Instante relativo sozinho continua funcionando (não pode ter quebrado).
        r.equal("F3 · instante relativo puro ainda vale",
                f.resolved(DateSpec(kind: .phrase, phrase: "daqui a meia hora")),
                "2026-03-10 14:30")
        r.equal("F3 · instante no início vence dia posterior",
                f.resolved(DateSpec(kind: .phrase, phrase: "daqui a 2 horas")),
                "2026-03-10 16:00")
        r.equal("F3 · alarme em minutos não vira horário",
                f.resolved(DateSpec(kind: .phrase, phrase: "amanhã às 9h, me avisa 15 minutos antes")),
                "2026-03-11 09:00")

        if let abs = f.parser.resolve(DateSpec(kind: .absolute, date: "2026-03-20")) {
            r.isTrue("absolute só data · isAllDay", abs.isAllDay)
            r.isFalse("absolute só data · hadExplicitTime", abs.hadExplicitTime)
        } else {
            r.check("absolute só data · flags", false, expected: "Resolved", actual: "nil")
        }
        if let withTime = f.parser.resolve(DateSpec(kind: .absolute, date: "2026-03-20", time: "16:45")) {
            r.isFalse("absolute com hora · isAllDay", withTime.isAllDay)
            r.isTrue("absolute com hora · hadExplicitTime", withTime.hadExplicitTime)
        } else {
            r.check("absolute com hora · flags", false, expected: "Resolved", actual: "nil")
        }
    }

    // MARK: - DateParser · durações

    private static func testDurations(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · durações")
        let p = f.parser
        r.equal("por 2 horas", p.parseDuration("por 2 horas") ?? -1, 120)
        r.equal("de 30 min", p.parseDuration("reunião de 30 min") ?? -1, 30)
        r.equal("durante uma hora", p.parseDuration("durante uma hora") ?? -1, 60)
        r.equal("for 45 minutes", p.parseDuration("for 45 minutes") ?? -1, 45)
        r.equal("for 2 hours", p.parseDuration("for 2 hours") ?? -1, 120)
        r.equal("de 1h30", p.parseDuration("reunião de 1h30") ?? -1, 90)
        r.equal("por meia hora", p.parseDuration("por meia hora") ?? -1, 30)
        r.equal("por uma hora e meia", p.parseDuration("por uma hora e meia") ?? -1, 90)
        r.equal("de duas horas", p.parseDuration("call de duas horas") ?? -1, 120)
        r.equal("sem duração", p.parseDuration("amanhã às 15h") ?? -1, -1)
        // "dentro de 2 horas" é quando, não quanto tempo.
        r.equal("dentro de 2 horas não é duração", p.parseDuration("dentro de 2 horas") ?? -1, -1)
        r.equal("daqui a 2 horas não é duração", p.parseDuration("daqui a 2 horas") ?? -1, -1)
    }

    // MARK: - Recorrência

    private static func testRecurrenceParsing(_ r: Runner, _ f: Fixture) {
        r.section("DateParser · recorrência")
        let p = f.parser
        func rule(_ text: String) -> String { p.parseRecurrence(text)?.rrule ?? "nil" }

        r.equal("todo dia", rule("todo dia"), "RRULE:FREQ=DAILY")
        r.equal("todos os dias", rule("todos os dias"), "RRULE:FREQ=DAILY")
        r.equal("todo dia às 8", rule("todo dia às 8"), "RRULE:FREQ=DAILY")
        r.equal("toda segunda", rule("toda segunda"), "RRULE:FREQ=WEEKLY;BYDAY=MO")
        r.equal("às segundas", rule("às segundas"), "RRULE:FREQ=WEEKLY;BYDAY=MO")
        r.equal("todo sábado", rule("todo sábado"), "RRULE:FREQ=WEEKLY;BYDAY=SA")
        r.equal("toda segunda e quarta", rule("toda segunda e quarta"), "RRULE:FREQ=WEEKLY;BYDAY=MO,WE")
        r.equal("toda semana", rule("toda semana"), "RRULE:FREQ=WEEKLY")
        r.equal("todo mês", rule("todo mês"), "RRULE:FREQ=MONTHLY")
        r.equal("todo ano", rule("todo ano"), "RRULE:FREQ=YEARLY")
        r.equal("a cada 2 semanas", rule("a cada 2 semanas"), "RRULE:FREQ=WEEKLY;INTERVAL=2")
        r.equal("a cada 3 dias", rule("a cada 3 dias"), "RRULE:FREQ=DAILY;INTERVAL=3")
        r.equal("de segunda a sexta", rule("de segunda a sexta"), "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")
        r.equal("todo dia útil", rule("todo dia útil"), "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")
        r.equal("todo dia 15", rule("todo dia 15"), "RRULE:FREQ=MONTHLY;BYMONTHDAY=15")
        r.equal("every day", rule("every day"), "RRULE:FREQ=DAILY")
        r.equal("every monday", rule("every monday"), "RRULE:FREQ=WEEKLY;BYDAY=MO")
        r.equal("every week", rule("every week"), "RRULE:FREQ=WEEKLY")
        r.equal("weekly", rule("weekly"), "RRULE:FREQ=WEEKLY")
        r.equal("daily", rule("daily"), "RRULE:FREQ=DAILY")
        r.equal("every 3 months", rule("every 3 months"), "RRULE:FREQ=MONTHLY;INTERVAL=3")
        r.equal("monday to friday", rule("monday to friday"), "RRULE:FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR")
        r.equal("sem recorrência", rule("amanhã às 15h"), "nil")
        // "reunião de 2 dias" é duração, não repetição.
        r.equal("duração não é recorrência", rule("reunião de 2 dias"), "nil")

        if let spec = p.parseRecurrence("a cada 2 semanas") {
            r.equal("a cada 2 semanas · frequency", spec.frequency, .weekly)
            r.equal("a cada 2 semanas · interval", spec.interval, 2)
        } else {
            r.check("a cada 2 semanas · spec", false, expected: "RecurrenceSpec", actual: "nil")
        }
        if let spec = p.parseRecurrence("toda quinta") {
            r.equal("toda quinta · weekdays", spec.weekdays, [5])
        } else {
            r.check("toda quinta · spec", false, expected: "RecurrenceSpec", actual: "nil")
        }
    }

    // MARK: - RecurrenceSpec.rrule (formato consumido por ICS e Google)

    private static func testRRule(_ r: Runner) {
        r.section("RecurrenceSpec.rrule (RFC 5545)")
        r.equal("diária simples",
                RecurrenceSpec(frequency: .daily).rrule, "RRULE:FREQ=DAILY")
        r.equal("interval 1 é omitido",
                RecurrenceSpec(frequency: .weekly, interval: 1).rrule, "RRULE:FREQ=WEEKLY")
        r.equal("interval > 1",
                RecurrenceSpec(frequency: .weekly, interval: 2).rrule, "RRULE:FREQ=WEEKLY;INTERVAL=2")
        r.equal("BYDAY em ordem",
                RecurrenceSpec(frequency: .weekly, weekdays: [1, 2, 6, 7]).rrule,
                "RRULE:FREQ=WEEKLY;BYDAY=SU,MO,FR,SA")
        r.equal("BYMONTHDAY",
                RecurrenceSpec(frequency: .monthly, dayOfMonth: 15).rrule,
                "RRULE:FREQ=MONTHLY;BYMONTHDAY=15")
        r.equal("BYMONTH",
                RecurrenceSpec(frequency: .yearly, monthOfYear: 12, count: nil).rrule,
                "RRULE:FREQ=YEARLY;BYMONTH=12")
        r.equal("COUNT",
                RecurrenceSpec(frequency: .daily, count: 10).rrule, "RRULE:FREQ=DAILY;COUNT=10")
        r.equal("UNTIL em UTC",
                RecurrenceSpec(frequency: .weekly, untilDate: "2027-03-15").rrule,
                "RRULE:FREQ=WEEKLY;UNTIL=20270315T235959Z")
        // COUNT e UNTIL são mutuamente exclusivos no RFC: COUNT vence.
        r.equal("COUNT tem prioridade sobre UNTIL",
                RecurrenceSpec(frequency: .daily, count: 3, untilDate: "2027-01-01").rrule,
                "RRULE:FREQ=DAILY;COUNT=3")
        r.equal("weekday inválido é descartado",
                RecurrenceSpec(frequency: .weekly, weekdays: [0, 3, 8]).rrule,
                "RRULE:FREQ=WEEKLY;BYDAY=TU")
        r.equal("weekdays vazio não emite BYDAY",
                RecurrenceSpec(frequency: .weekly, weekdays: []).rrule, "RRULE:FREQ=WEEKLY")

        // Invariantes que o arquivo .ics depende: linha única, sem caractere que
        // precisaria de escape, sempre com o prefixo da propriedade.
        let sample = RecurrenceSpec(frequency: .weekly, interval: 2, weekdays: [2, 4], count: 8).rrule
        r.isTrue("rrule começa com RRULE:", sample.hasPrefix("RRULE:"))
        r.isFalse("rrule não tem quebra de linha", sample.contains("\n") || sample.contains("\r"))
        r.isFalse("rrule não tem caractere de escape", sample.contains("\\"))
        r.isTrue("rrule cabe em uma linha de 75 octetos", sample.utf8.count <= 75)
    }

    // MARK: - Note.syncHash

    private static func testSyncHash(_ r: Runner) {
        r.section("Note.syncHash")
        // O hash usa String.hashValue, que é semeado por processo: o valor muda
        // entre execuções. O contrato testável é a ESTABILIDADE dentro da mesma
        // execução — mesmo conteúdo, mesmo hash — e a sensibilidade ao conteúdo
        // que vai para o calendário.
        let due = Date(timeIntervalSince1970: 1_772_000_000)
        var a = Note()
        a.title = "Dentista"
        a.body = "levar exames"
        a.location = "Clínica"
        a.dueDate = due
        a.alarmsMinutesBefore = [0, 10]

        var b = a
        b.id = UUID()
        b.createdAt = Date(timeIntervalSince1970: 1)
        b.updatedAt = Date(timeIntervalSince1970: 2)
        r.equal("mesmo conteúdo → mesmo hash", a.syncHash, b.syncHash)

        var sameAgain = a
        r.equal("hash é determinístico na mesma execução", a.syncHash, sameAgain.syncHash)
        sameAgain.rawTranscript = "marcar dentista pra amanhã"
        sameAgain.tags = ["saúde"]
        sameAgain.confidence = 0.42
        r.equal("campos irrelevantes não mudam o hash", a.syncHash, sameAgain.syncHash)

        var changedTitle = a
        changedTitle.title = "Dentista (remarcado)"
        r.isFalse("título diferente → hash diferente", changedTitle.syncHash == a.syncHash)

        var changedDate = a
        changedDate.dueDate = due.addingTimeInterval(3600)
        r.isFalse("data diferente → hash diferente", changedDate.syncHash == a.syncHash)

        var changedStatus = a
        changedStatus.status = .done
        r.isFalse("status diferente → hash diferente", changedStatus.syncHash == a.syncHash)

        var changedAlarms = a
        changedAlarms.alarmsMinutesBefore = [0]
        r.isFalse("alarmes diferentes → hash diferente", changedAlarms.syncHash == a.syncHash)

        var changedRecurrence = a
        changedRecurrence.recurrence = RecurrenceSpec(frequency: .weekly, weekdays: [3])
        r.isFalse("recorrência diferente → hash diferente", changedRecurrence.syncHash == a.syncHash)

        r.equal("hash tem 8 caracteres", a.syncHash.count, 8)
        r.isTrue("hash é hexadecimal",
                 a.syncHash.allSatisfy { $0.isHexDigit && !$0.isUppercase })

        // Nota sem data também precisa de hash utilizável.
        let empty = Note()
        r.equal("nota vazia · hash com 8 caracteres", empty.syncHash.count, 8)
    }

    // MARK: - Settings · decodificação tolerante

    private static func testSettingsDecoding(_ r: Runner) {
        r.section("Settings · decodificação tolerante")
        let decoder = JSONDecoder()
        let def = Settings.default

        func decode(_ json: String) -> Settings? {
            try? decoder.decode(Settings.self, from: Data(json.utf8))
        }

        // JSON vazio: tudo volta ao padrão, nada explode.
        if let s = decode("{}") {
            r.equal("JSON vazio · whisperModelID", s.whisperModelID, def.whisperModelID)
            r.equal("JSON vazio · digestHour", s.digestHour, def.digestHour)
            r.equal("JSON vazio · llmBackend", s.llmBackend, def.llmBackend)
        } else {
            r.check("JSON vazio decodifica", false, expected: "Settings", actual: "nil")
        }

        // Campo faltando: mantém o default e preserva o que veio.
        if let s = decode("{\"whisperThreads\": 4}") {
            r.equal("campo presente é respeitado", s.whisperThreads, 4)
            r.equal("campo ausente cai no default", s.whisperModelID, def.whisperModelID)
            r.equal("campo ausente · beam", s.whisperBeamSize, def.whisperBeamSize)
        } else {
            r.check("campo faltando decodifica", false, expected: "Settings", actual: "nil")
        }

        // Campo desconhecido (versão futura do app) não pode invalidar o arquivo.
        if let s = decode("{\"campoDoFuturo\": 42, \"digestHour\": 6, \"outroCampo\": {\"a\": 1}}") {
            r.equal("campo desconhecido é ignorado", s.digestHour, 6)
            r.equal("campo desconhecido · resto no default", s.keepAudio, def.keepAudio)
        } else {
            r.check("campo desconhecido decodifica", false, expected: "Settings", actual: "nil")
        }

        // Tipo errado cai no default em vez de derrubar tudo.
        if let s = decode("{\"whisperThreads\": \"oito\", \"digestMinute\": 30}") {
            r.equal("tipo errado cai no default", s.whisperThreads, def.whisperThreads)
            r.equal("vizinho válido é preservado", s.digestMinute, 30)
        } else {
            r.check("tipo errado decodifica", false, expected: "Settings", actual: "nil")
        }

        // Enum desconhecido também precisa degradar.
        if let s = decode("{\"llmBackend\": \"backend-que-nao-existe\", \"ollamaModel\": \"qwen3:8b\"}") {
            r.equal("enum inválido cai no default", s.llmBackend, def.llmBackend)
            r.equal("enum inválido · vizinho preservado", s.ollamaModel, "qwen3:8b")
        } else {
            r.check("enum inválido decodifica", false, expected: "Settings", actual: "nil")
        }

        // Coleções.
        if let s = decode("{\"enabledProviders\": [\"apple.reminders\", \"webhook\"], \"defaultAlarmsMinutesBefore\": [5, 30]}") {
            r.isTrue("Set<ProviderID> decodifica",
                     s.enabledProviders == Set<ProviderID>([.appleReminders, .webhook]))
            r.equal("array de inteiros decodifica", s.defaultAlarmsMinutesBefore, [5, 30])
        } else {
            r.check("coleções decodificam", false, expected: "Settings", actual: "nil")
        }

        // Ida e volta preserva tudo.
        var custom = Settings.default
        custom.whisperModelID = "small"
        custom.ollamaModel = "llama3.2:3b"
        custom.defaultTimeOfDayHour = 7
        custom.enabledProviders = [.appleCalendar, .ics]
        custom.uiLanguage = .en
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(custom),
           let back = try? decoder.decode(Settings.self, from: data) {
            r.isTrue("round-trip preserva o conteúdo", back == custom)
            r.equal("round-trip · hora padrão", back.defaultTimeOfDayHour, 7)
        } else {
            r.check("round-trip codifica e decodifica", false, expected: "Settings", actual: "erro")
        }

        // JSON corrompido não deve virar Settings silenciosamente.
        r.isTrue("JSON inválido devolve nil", decode("{isso não é json}") == nil)
    }

    // MARK: - IntentExtractor · saneamento do `location`

    /// Modelos pequenos ecoam a frase inteira (ou repetem o título) no campo
    /// `location`, e esse texto vai direto para o LOCATION: do evento no
    /// Calendário e no .ics. Observado de verdade com qwen3:4b na fixture
    /// "Daqui a duas horas ligar para o contador.".
    private static func testLocationSanitization(_ r: Runner) {
        r.section("IntentExtractor · location")

        let transcript = "Daqui a duas horas ligar para o contador."
        let title = "Ligar pro contador"
        func sane(_ raw: String?) -> String? {
            IntentText.sanitizeLocation(raw, transcript: transcript, title: title)
        }

        r.isTrue("eco da fala inteira é descartado", sane(transcript) == nil)
        r.isTrue("eco com caixa/acento diferentes é descartado",
                 sane("DAQUI A DUAS HORAS LIGAR PARA O CONTADOR") == nil)
        r.isTrue("eco com espaços extras é descartado",
                 sane("  Daqui a duas   horas ligar para o contador  ") == nil)
        r.isTrue("repetição do título é descartada", sane(title) == nil)
        r.isTrue("nil continua nil", sane(nil) == nil)
        r.isTrue("string vazia vira nil", sane("   ") == nil)
        r.isTrue("só pontuação vira nil", sane(" ... ") == nil)
        r.equal("lugar curto é preservado", sane("Sala 3"), "Sala 3")
        r.equal("endereço longo é preservado",
                sane("Av. Paulista 900, 12º andar"), "Av. Paulista 900, 12º andar")
        r.equal("espaços internos são normalizados", sane("Sala   3"), "Sala 3")

        // O modelo escreve o texto de "não sei" em vez de devolver null. Sem
        // filtro isso vira o LOCATION: do evento no Calendário e no .ics.
        // As asserções passam pelo `sanitizeLocation` de verdade — checar só a
        // pertinência ao Set provaria apenas que o Set contém o que ele contém.
        r.isTrue("placeholder 'não especificado' é descartado", sane("não especificado") == nil)
        r.isTrue("placeholder 'N/A' é descartado (caixa alta)", sane("N/A") == nil)
        r.isTrue("placeholder 'None.' é descartado (com pontuação)", sane("None.") == nil)
        r.isTrue("placeholder 'a definir' é descartado", sane("a definir") == nil)
        r.equal("'Sala de reuniões' NÃO é placeholder",
                sane("Sala de reuniões"), "Sala de reuniões")
        r.equal("'Consultório' NÃO é placeholder", sane("Consultório"), "Consultório")
    }
}
