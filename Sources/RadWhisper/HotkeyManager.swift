import AppKit
import CoreGraphics
import RadWhisperCore

/// Raccourci décrit dans config.json : "alt_droite", "f13", "ctrl+alt+n"…
struct Hotkey: Equatable {
    enum Kind: Equatable {
        /// Touche de modification seule (détectée via flagsChanged)
        case modifier(keyCode: Int64, deviceMask: UInt64)
        /// Touche ordinaire, avec éventuellement des modificateurs exigés
        case key(keyCode: Int64, flags: CGEventFlags)
    }
    let kind: Kind
    let label: String

    static let modifierMask: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]

    static let modifierKeys: [String: (Int64, UInt64)] = [
        "alt_droite": (61, 0x40), "alt_gauche": (58, 0x20),
        "cmd_droite": (54, 0x10), "cmd_gauche": (55, 0x08),
        "maj_droite": (60, 0x04), "maj_gauche": (56, 0x02),
        "ctrl_droite": (62, 0x2000), "ctrl_gauche": (59, 0x01),
        "fn": (63, 0x800000),
    ]

    // Codes de touches physiques (position QWERTY)
    static let keyCodes: [String: Int64] = {
        var m: [String: Int64] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11,
            "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
            "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35,
            "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
            "entree": 36, "tab": 48, "espace": 49, "effacer": 51, "echap": 53,
            "gauche": 123, "droite": 124, "bas": 125, "haut": 126,
        ]
        let f: [Int64] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        for (i, code) in f.enumerated() { m["f\(i + 1)"] = code }
        return m
    }()

    init?(_ spec: String) {
        let s = spec.lowercased().trimmingCharacters(in: .whitespaces)
        label = spec
        if let (code, mask) = Self.modifierKeys[s] {
            kind = .modifier(keyCode: code, deviceMask: mask)
            return
        }
        var flags: CGEventFlags = []
        var keyName: String?
        for part in s.split(separator: "+").map(String.init) {
            switch part {
            case "cmd", "commande": flags.insert(.maskCommand)
            case "alt", "option": flags.insert(.maskAlternate)
            case "ctrl", "control": flags.insert(.maskControl)
            case "maj", "shift": flags.insert(.maskShift)
            default: keyName = part
            }
        }
        guard let k = keyName, let code = Self.keyCodes[k] else { return nil }
        kind = .key(keyCode: code, flags: flags)
    }

    func matchesKey(_ code: Int64, flags: CGEventFlags) -> Bool {
        guard case .key(let c, let f) = kind else { return false }
        return c == code && flags.intersection(Self.modifierMask) == f
    }
}

/// Raccourcis globaux via un CGEventTap (nécessite l'autorisation Accessibilité).
///
/// Les événements correspondant à nos raccourcis sont « avalés » pour ne pas
/// atteindre l'application active ; une touche de modification seule
/// (Option droite) n'est jamais avalée. Si une autre touche est pressée
/// pendant qu'elle est maintenue (ex. Option+E pour « ´ »), la dictée est
/// annulée : c'était un raccourci clavier, pas une dictée.
final class HotkeyManager {
    enum Action { case dictateDown, dictateUp, dictateAbort, nextField, previousField, cancel, repaste, correctSelection }

    /// Marque nos propres événements synthétiques (Cmd+V) pour les ignorer.
    static let syntheticMarker: Int64 = 0x5241_4457  // "RADW"

    var onAction: ((Action) -> Void)?
    /// Dictée en cours (Échap n'est intercepté que pendant une dictée) ; écrit par le fil principal, lu par le fil du clavier.
    var recording: Bool {
        get { recordingLock.lock(); defer { recordingLock.unlock() }; return _recording }
        set { recordingLock.lock(); _recording = newValue; recordingLock.unlock() }
    }
    private var _recording = false
    private let recordingLock = NSLock()

    private var dictate: Hotkey?
    private var next: Hotkey?
    private var previous: Hotkey?
    private var cancelKey: Hotkey?
    private var repasteKey: Hotkey?
    private var correctKey: Hotkey?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var modifierHeld = false
    private var keyHeld = false

    func configure(_ r: AppSettings.Raccourcis) -> [String] {
        var invalid: [String] = []
        func parse(_ s: String) -> Hotkey? {
            if s.isEmpty { return nil }
            if let h = Hotkey(s) { return h }
            invalid.append(s)
            return nil
        }
        dictate = parse(r.dicter)
        next = parse(r.champSuivant)
        previous = parse(r.champPrecedent)
        cancelKey = parse(r.annuler)
        repasteKey = parse(r.recoller)
        correctKey = parse(r.corrigerSelection)
        return invalid
    }

    @discardableResult
    func start() -> Bool {
        stop()
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: event)
        }
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            Log.app.error("Impossible de créer le CGEventTap (autorisation Accessibilité ?)")
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
        // Fil dédié : si le fil principal est occupé (boîte de dialogue système,
        // chargement…), le clavier du Mac continue de fonctionner.
        let loop = Self.tapRunLoop
        CFRunLoopAddSource(loop, source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        CFRunLoopWakeUp(loop)
        return true
    }

    func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(Self.tapRunLoop, s, .commonModes) }
        tap = nil
        source = nil
    }

    /// Boucle d'événements du fil réservé à l'interception du clavier.
    private static let tapRunLoop: CFRunLoop = {
        var loop: CFRunLoop?
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread {
            loop = CFRunLoopGetCurrent()
            // Source factice : la boucle ne s'arrête pas faute de source
            var ctx = CFRunLoopSourceContext()
            let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx)
            CFRunLoopAddSource(loop, keepAlive, .commonModes)
            ready.signal()
            while true { CFRunLoopRun() }
        }
        thread.name = "fr.radwhisper.clavier"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return loop!
    }()

    private func emit(_ a: Action) {
        DispatchQueue.main.async { [weak self] in self?.onAction?(a) }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticMarker { return pass }

        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        // Touche de dictée = modificateur seul
        if case .modifier(let mcode, let dmask)? = dictate?.kind {
            if type == .flagsChanged && code == mcode {
                let down = (flags.rawValue & dmask) != 0
                if down && !modifierHeld {
                    modifierHeld = true
                    emit(.dictateDown)
                } else if !down && modifierHeld {
                    modifierHeld = false
                    emit(.dictateUp)
                }
                return pass
            }
            if type == .keyDown && modifierHeld {
                // Combinaison (Option+E…) : ce n'était pas une dictée
                modifierHeld = false
                emit(.dictateAbort)
                return pass
            }
        }

        guard type == .keyDown || type == .keyUp else { return pass }
        let isDown = type == .keyDown
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // Touche de dictée = touche ordinaire (F13, ctrl+alt+d…)
        if let d = dictate, case .key(let dcode, _) = d.kind, code == dcode {
            if isDown && d.matchesKey(code, flags: flags) {
                if !isRepeat && !keyHeld {
                    keyHeld = true
                    emit(.dictateDown)
                }
                return nil
            }
            if !isDown && keyHeld {
                keyHeld = false
                emit(.dictateUp)
                return nil
            }
        }

        guard isDown else { return pass }
        if let k = cancelKey, k.matchesKey(code, flags: flags), recording {
            emit(.cancel)
            return nil
        }
        if let k = next, k.matchesKey(code, flags: flags) { if !isRepeat { emit(.nextField) }; return nil }
        if let k = previous, k.matchesKey(code, flags: flags) { if !isRepeat { emit(.previousField) }; return nil }
        if let k = repasteKey, k.matchesKey(code, flags: flags) { if !isRepeat { emit(.repaste) }; return nil }
        if let k = correctKey, k.matchesKey(code, flags: flags) { if !isRepeat { emit(.correctSelection) }; return nil }
        return pass
    }
}
