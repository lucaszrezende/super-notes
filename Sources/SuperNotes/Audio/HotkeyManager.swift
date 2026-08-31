import Foundation
import AppKit
import Carbon
import Carbon.HIToolbox
import Combine

// MARK: - Ponte Carbon

/// Assinatura ('SNky') que identifica os atalhos deste app entre os do sistema.
private let kHotkeySignature: OSType = 0x534E_6B79

private enum HotkeySlot: UInt32 {
    case capture = 1
    case textCapture = 2
    case escape = 3
}

/// Tabela global de callbacks. O handler Carbon é uma função C sem contexto, e
/// passar `self` por `userData` exigiria gerenciar memória na mão — a tabela é
/// mais simples e igualmente segura (protegida por lock).
private final class HotkeyRegistry: @unchecked Sendable {
    struct Binding {
        var pressed: (() -> Void)?
        var released: (() -> Void)?
    }

    static let shared = HotkeyRegistry()
    private let lock = NSLock()
    private var bindings: [UInt32: Binding] = [:]

    func set(_ id: UInt32, _ binding: Binding?) {
        lock.lock(); bindings[id] = binding; lock.unlock()
    }

    func clear() {
        lock.lock(); bindings.removeAll(); lock.unlock()
    }

    func dispatch(_ id: UInt32, kind: UInt32) {
        lock.lock()
        let binding = bindings[id]
        lock.unlock()
        guard let binding else { return }
        if kind == UInt32(kEventHotKeyPressed) {
            binding.pressed?()
        } else if kind == UInt32(kEventHotKeyReleased) {
            binding.released?()
        }
    }
}

/// Handler C instalado no event target da aplicação. Recebe press E release, o
/// que é exatamente o que viabiliza o "segurar para falar" sem permissão de
/// Acessibilidade.
private func superNotesHotkeyHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event else { return OSStatus(eventNotHandledErr) }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr, hotKeyID.signature == kHotkeySignature else {
        return OSStatus(eventNotHandledErr)
    }
    HotkeyRegistry.shared.dispatch(hotKeyID.id, kind: GetEventKind(event))
    return noErr
}

// MARK: - HotkeyManager

/// Atalho global do Super Notes.
///
/// Caminho primário: `RegisterEventHotKey` do Carbon. É a única API do macOS que
/// entrega press e release de um atalho global sem exigir permissão de
/// Acessibilidade — sem ela o "segurar para falar" seria impossível fora da
/// sandbox de permissões. O modo `.modifierHold` (segurar ⌥ puro) não tem
/// equivalente em Carbon e por isso depende de `NSEvent` + Acessibilidade.
@MainActor
final class HotkeyManager: ObservableObject {

    @Published private(set) var lastError: String?
    @Published private(set) var accessibilityGranted: Bool

    // Carbon
    private var eventHandler: EventHandlerRef?
    private var captureHotKey: EventHotKeyRef?
    private var textHotKey: EventHotKeyRef?
    private var escapeHotKey: EventHotKeyRef?

    // Estado da captura
    private var mode: HotkeyMode = .pushToTalk
    private var isCapturing = false
    private var onStart: (() -> Void)?
    private var onStop: (() -> Void)?
    private var onCancel: (() -> Void)?

    // Monitores NSEvent
    private var flagsGlobalMonitor: Any?
    private var flagsLocalMonitor: Any?
    private var escapeLocalMonitor: Any?
    private var shortcutGlobalMonitor: Any?
    private var shortcutLocalMonitor: Any?
    private var modifierMask: NSEvent.ModifierFlags = []

    init() {
        accessibilityGranted = AXIsProcessTrusted()
        installEventHandlerIfNeeded()
    }

    // MARK: - Registro

    func registerCapture(
        keyCode: UInt32,
        modifiers: UInt32,
        mode: HotkeyMode,
        onStart: @escaping () -> Void,
        onStop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        unregisterCapture()
        self.onStart = onStart
        self.onStop = onStop
        self.onCancel = onCancel

        var effective = mode
        if mode == .modifierHold {
            accessibilityGranted = AXIsProcessTrusted()
            if !accessibilityGranted {
                // Degradação real: o app continua utilizável no modo Carbon.
                effective = .pushToTalk
                lastError = "“Segurar modificador” precisa da permissão de Acessibilidade. "
                    + "Usando “Segurar para falar” (\(HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers))) "
                    + "até você autorizar em Ajustes do Sistema → Privacidade e Segurança → Acessibilidade."
                Log.warn("modifierHold sem Acessibilidade — caiu para pushToTalk", category: "hotkey")
            }
        }
        self.mode = effective

        switch effective {
        case .pushToTalk, .toggle:
            registerCarbonCapture(keyCode: keyCode, modifiers: modifiers, toggle: effective == .toggle)
        case .modifierHold:
            startModifierHoldMonitors(modifiers: modifiers)
        }
    }

    func registerTextCapture(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        installEventHandlerIfNeeded()
        if let textHotKey {
            UnregisterEventHotKey(textHotKey)
            self.textHotKey = nil
        }
        HotkeyRegistry.shared.set(
            HotkeySlot.textCapture.rawValue,
            .init(pressed: { Task { @MainActor in action() } }, released: nil)
        )
        textHotKey = registerHotKey(
            id: HotkeySlot.textCapture.rawValue,
            keyCode: keyCode,
            modifiers: modifiers,
            label: "captura de texto"
        )
    }

    func unregisterAll() {
        unregisterCapture()
        if let textHotKey {
            UnregisterEventHotKey(textHotKey)
            self.textHotKey = nil
        }
        HotkeyRegistry.shared.clear()
        endRecordingShortcut()
    }

    // MARK: - Descrição legível

    /// Ex.: `describe(keyCode: 49, modifiers: optionKey)` → "⌥Space".
    static func describe(keyCode: UInt32, modifiers: UInt32) -> String {
        var text = ""
        // Ordem canônica dos menus da Apple: ⌃ ⌥ ⇧ ⌘.
        if modifiers & UInt32(controlKey) != 0 { text += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { text += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { text += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { text += "⌘" }
        return text + HotkeyManager.keyName(keyCode)
    }

    // MARK: - Captura interativa de atalho (tela de Ajustes)

    func beginRecordingShortcut(onCapture: @escaping (UInt32, UInt32) -> Void) {
        endRecordingShortcut()

        // Fechado compartilhado pelos dois monitores. Devolve `true` quando o
        // evento foi consumido (e portanto não deve chegar à app em foco).
        let handle: (NSEvent) -> Bool = { [weak self] event in
            let code = UInt32(event.keyCode)
            let mods = HotkeyManager.carbonModifiers(from: event.modifierFlags)
            if code == UInt32(kVK_Escape) && mods == 0 {
                Task { @MainActor in self?.endRecordingShortcut() }
                return true
            }
            // Atalho global sem modificador roubaria teclas normais do sistema;
            // teclas de função são a exceção aceitável.
            guard mods != 0 || HotkeyManager.functionKeyCodes.contains(code) else { return false }
            Task { @MainActor in
                self?.endRecordingShortcut()
                onCapture(code, mods)
            }
            return true
        }

        shortcutLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event) ? nil : event
        }
        // Best-effort: só funciona com Acessibilidade concedida, mas o monitor
        // local já cobre o caso normal (a janela de Ajustes está em foco).
        shortcutGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            _ = handle(event)
        }
    }

    func endRecordingShortcut() {
        if let shortcutLocalMonitor { NSEvent.removeMonitor(shortcutLocalMonitor) }
        if let shortcutGlobalMonitor { NSEvent.removeMonitor(shortcutGlobalMonitor) }
        shortcutLocalMonitor = nil
        shortcutGlobalMonitor = nil
    }

    // MARK: - Acessibilidade

    func requestAccessibilityIfNeeded() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let granted = AXIsProcessTrustedWithOptions([promptKey: true] as CFDictionary)
        accessibilityGranted = granted
        if granted {
            lastError = nil
            Log.info("permissão de Acessibilidade concedida", category: "hotkey")
        } else {
            lastError = "Autorize o Super Notes em Ajustes do Sistema → Privacidade e Segurança → Acessibilidade "
                + "e reinicie o app para usar o modo “Segurar modificador”."
        }
    }

    // MARK: - Interno: Carbon

    private func installEventHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        let specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            superNotesHotkeyHandler,
            .init(specs.count),
            specs,
            nil,
            &eventHandler
        )
        if status != noErr {
            eventHandler = nil
            lastError = "Não foi possível instalar o monitor de atalhos globais (código \(status))."
            Log.error("InstallEventHandler falhou com \(status)", category: "hotkey")
        }
    }

    private func registerCarbonCapture(keyCode: UInt32, modifiers: UInt32, toggle: Bool) {
        installEventHandlerIfNeeded()
        let binding: HotkeyRegistry.Binding
        if toggle {
            binding = .init(
                pressed: { [weak self] in Task { @MainActor in self?.toggleCapture() } },
                released: nil
            )
        } else {
            binding = .init(
                pressed: { [weak self] in Task { @MainActor in self?.beginCapture() } },
                released: { [weak self] in Task { @MainActor in self?.endCapture() } }
            )
        }
        HotkeyRegistry.shared.set(HotkeySlot.capture.rawValue, binding)
        captureHotKey = registerHotKey(
            id: HotkeySlot.capture.rawValue,
            keyCode: keyCode,
            modifiers: modifiers,
            label: "captura de voz"
        )
        if captureHotKey != nil { lastError = nil }
    }

    private func registerHotKey(id: UInt32, keyCode: UInt32, modifiers: UInt32, label: String) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: kHotkeySignature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else {
            let human = HotkeyManager.describe(keyCode: keyCode, modifiers: modifiers)
            lastError = "Não foi possível registrar \(human) para \(label). "
                + "Outro app provavelmente já usa essa combinação — escolha outra em Ajustes → Atalhos."
            Log.error("RegisterEventHotKey(\(label), \(human)) falhou com \(status)", category: "hotkey")
            return nil
        }
        return ref
    }

    private func unregisterCapture() {
        if let captureHotKey {
            UnregisterEventHotKey(captureHotKey)
            self.captureHotKey = nil
        }
        HotkeyRegistry.shared.set(HotkeySlot.capture.rawValue, nil)
        stopModifierHoldMonitors()
        unregisterEscape()
        isCapturing = false
        onStart = nil
        onStop = nil
        onCancel = nil
    }

    // MARK: - Interno: máquina de estados da captura

    private func beginCapture() {
        guard !isCapturing else { return }
        isCapturing = true
        registerEscape()
        onStart?()
    }

    private func endCapture() {
        guard isCapturing else { return }
        isCapturing = false
        unregisterEscape()
        onStop?()
    }

    private func cancelCapture() {
        guard isCapturing else { return }
        isCapturing = false
        unregisterEscape()
        onCancel?()
    }

    private func toggleCapture() {
        if isCapturing { endCapture() } else { beginCapture() }
    }

    /// Esc vira atalho global apenas durante a gravação — assim ele cancela a
    /// captura de qualquer app, mas não é sequestrado do sistema o tempo todo.
    private func registerEscape() {
        guard escapeHotKey == nil else { return }
        HotkeyRegistry.shared.set(
            HotkeySlot.escape.rawValue,
            .init(pressed: { [weak self] in Task { @MainActor in self?.cancelCapture() } }, released: nil)
        )
        escapeHotKey = registerHotKey(
            id: HotkeySlot.escape.rawValue,
            keyCode: UInt32(kVK_Escape),
            modifiers: 0,
            label: "cancelar gravação"
        )
        // Rede de segurança para quando a janela do próprio app está em foco.
        escapeLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == UInt16(kVK_Escape) else { return event }
            Task { @MainActor in self?.cancelCapture() }
            return nil
        }
    }

    private func unregisterEscape() {
        if let escapeHotKey {
            UnregisterEventHotKey(escapeHotKey)
            self.escapeHotKey = nil
        }
        HotkeyRegistry.shared.set(HotkeySlot.escape.rawValue, nil)
        if let escapeLocalMonitor { NSEvent.removeMonitor(escapeLocalMonitor) }
        escapeLocalMonitor = nil
    }

    // MARK: - Interno: modo "segurar modificador"

    private func startModifierHoldMonitors(modifiers: UInt32) {
        modifierMask = HotkeyManager.eventModifiers(from: modifiers)
        guard !modifierMask.isEmpty else {
            lastError = "Nenhum modificador escolhido para o modo “Segurar modificador”."
            Log.warn("modifierHold sem máscara de modificadores", category: "hotkey")
            return
        }
        let react: (NSEvent) -> Void = { [weak self] event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            Task { @MainActor in self?.handleFlagsChanged(flags) }
        }
        flagsGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: react)
        flagsLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
            react(event)
            return event
        }
    }

    private func stopModifierHoldMonitors() {
        if let flagsGlobalMonitor { NSEvent.removeMonitor(flagsGlobalMonitor) }
        if let flagsLocalMonitor { NSEvent.removeMonitor(flagsLocalMonitor) }
        flagsGlobalMonitor = nil
        flagsLocalMonitor = nil
        modifierMask = []
    }

    private func handleFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        guard !modifierMask.isEmpty else { return }
        let held = flags.intersection(modifierMask) == modifierMask
        if held { beginCapture() } else { endCapture() }
    }

    // MARK: - Conversões de modificadores

    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        return mask
    }

    static func eventModifiers(from carbon: UInt32) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if carbon & UInt32(controlKey) != 0 { flags.insert(.control) }
        if carbon & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbon & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if carbon & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return flags
    }

    // MARK: - Nomes de tecla

    private static let functionKeyCodes: Set<UInt32> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113
    ]

    private static let keyNames: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
        27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
        36: "↩", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
        45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space", 50: "`", 51: "⌫", 53: "⎋",
        65: "Num.", 67: "Num*", 69: "Num+", 71: "⌧", 75: "Num/", 76: "⌤", 78: "Num-",
        81: "Num=", 82: "Num0", 83: "Num1", 84: "Num2", 85: "Num3", 86: "Num4",
        87: "Num5", 88: "Num6", 89: "Num7", 91: "Num8", 92: "Num9",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9", 103: "F11",
        105: "F13", 107: "F14", 109: "F10", 111: "F12", 113: "F15", 114: "Help",
        115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2", 121: "⇟",
        122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑"
    ]

    private static func keyName(_ keyCode: UInt32) -> String {
        keyNames[keyCode] ?? "Tecla \(keyCode)"
    }
}
