import Foundation
import IOKit.hid

/// Boutons d'un micro de dictée USB (Philips SpeechMike, Nuance PowerMic…).
///
/// Chaque bouton est identifié par « page:usage » (en hexadécimal). Beaucoup de
/// micros (dont les SpeechMike) codent plusieurs boutons dans un même élément :
/// la valeur désigne alors le bouton, et la clé devient « page:usage=valeur ».
/// Le plus simple est d'utiliser l'assistant (menu ▸ Configurer le micro de
/// dictée…), qui remplit ces clés tout seul. À la main, dans config.json :
///     "boutons": { "0xff00:0x3": "dicter", "0xff00:0x1=4": "champ_suivant" }
final class HIDManager {
    enum Action: String, CaseIterable {
        case dicter, bascule, champSuivant = "champ_suivant", champPrecedent = "champ_precedent"
        case annuler, recoller
    }

    /// Fabricants de micros de dictée : Philips / Speech Processing Solutions,
    /// Nuance (PowerMic), Olympus.
    static let dictationVendors = [0x0911, 0x0554, 0x07B4]
    static let dictationKeywords = ["speechmike", "powermic", "dictation", "dictée", "philips", "nuance", "olympus"]

    var onButton: ((Action, Bool) -> Void)?   // (action, pressé)
    /// Apprentissage : chaque bouton pressé (clé) ou relâché.
    var onLearn: ((String, Bool) -> Void)?

    private var manager: IOHIDManager?
    private var mapping: [String: Action] = [:]
    /// Dernière valeur non nulle des éléments à plusieurs bits (bouton tenu).
    private var held: [String: Int] = [:]

    /// vendorID 0 = tous les micros de dictée connus.
    @discardableResult
    func start(vendorID: Int, productID: Int, exclusive: Bool, buttons: [String: String]) -> Bool {
        stop()
        mapping = [:]
        held = [:]
        for (k, v) in buttons {
            if let a = Action(rawValue: v) { mapping[Self.normalize(k)] = a }
        }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        if vendorID == 0 {
            let all = Self.dictationVendors.map { [kIOHIDVendorIDKey: $0] }
            IOHIDManagerSetDeviceMatchingMultiple(m, all as CFArray)
        } else {
            var match: [String: Any] = [kIOHIDVendorIDKey: vendorID]
            if productID != 0 { match[kIOHIDProductIDKey] = productID }
            IOHIDManagerSetDeviceMatching(m, match as CFDictionary)
        }

        let callback: IOHIDValueCallback = { context, _, _, value in
            guard let context else { return }
            let me = Unmanaged<HIDManager>.fromOpaque(context).takeUnretainedValue()
            me.handle(value)
        }
        IOHIDManagerRegisterInputValueCallback(m, callback, Unmanaged.passUnretained(self).toOpaque())
        // Modes « communs » : les boutons restent actifs pendant une boîte de dialogue
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        let opts = exclusive ? IOOptionBits(kIOHIDOptionsTypeSeizeDevice) : IOOptionBits(kIOHIDOptionsTypeNone)
        let res = IOHIDManagerOpen(m, opts)
        manager = m
        if res != kIOReturnSuccess {
            Log.app.error("Ouverture HID impossible (\(res)) — autorisation « Surveillance de l'entrée » ?")
            return false
        }
        return true
    }

    func stop() {
        if let m = manager {
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
    }

    /// « 0xFF00:3=0x04 » → « 0xff00:0x3=4 »
    static func normalize(_ key: String) -> String {
        func num(_ s: Substring) -> Int? {
            let t = s.trimmingCharacters(in: .whitespaces).lowercased()
            return t.hasPrefix("0x") ? Int(t.dropFirst(2), radix: 16) : Int(t)
        }
        let lower = key.lowercased()
        let main = lower.split(separator: "=", maxSplits: 1)
        let parts = main[0].split(separator: ":").map { p in num(p).map { String(format: "0x%x", $0) } ?? String(p) }
        var out = parts.joined(separator: ":")
        if main.count == 2 { out += "=" + (num(main[1]).map(String.init) ?? String(main[1])) }
        return out
    }

    private func handle(_ value: IOHIDValue) {
        let el = IOHIDValueGetElement(value)
        let page = Int(IOHIDElementGetUsagePage(el))
        let usage = Int(IOHIDElementGetUsage(el))
        let v = IOHIDValueGetIntegerValue(value)
        // Ignore les éléments sans usage et les axes (boule / souris du micro)
        guard usage != 0, usage != 0xFFFF_FFFF else { return }
        if page == 0x1, (0x30...0x38).contains(usage) { return }
        if IOHIDElementGetType(el) == kIOHIDElementTypeInput_Axis { return }
        let base = String(format: "0x%x:0x%x", page, usage)

        if IOHIDElementGetReportSize(el) <= 1 {
            emit(base, v != 0)
            return
        }
        // Élément à plusieurs bits : la valeur désigne le bouton (ou la position du curseur)
        if let previous = held[base], previous != v {
            held[base] = nil
            emit("\(base)=\(previous)", false)
        }
        if v != 0, held[base] == nil {
            held[base] = v
            emit("\(base)=\(v)", true)
        }
    }

    private func emit(_ key: String, _ pressed: Bool) {
        if let learn = onLearn {
            learn(key, pressed)
            return
        }
        guard let action = mapping[key] else { return }
        onButton?(action, pressed)
    }

    struct Device: Hashable {
        let name: String
        let vendorID: Int
        let productID: Int
        var isDictation: Bool {
            HIDManager.dictationVendors.contains(vendorID)
                || HIDManager.dictationKeywords.contains { name.lowercased().contains($0) }
        }
        var label: String {
            "\(name) (0x\(String(vendorID, radix: 16)):0x\(String(productID, radix: 16)))"
        }
    }

    /// Périphériques HID connectés, sans doublon, micros de dictée en premier.
    static func devices() -> [Device] {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, nil)
        guard let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else { return [] }
        let list = Set(set.map { d -> Device in
            func prop(_ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }
            return Device(name: prop(kIOHIDProductKey) as? String ?? "?",
                          vendorID: prop(kIOHIDVendorIDKey) as? Int ?? 0,
                          productID: prop(kIOHIDProductIDKey) as? Int ?? 0)
        }).filter { $0.vendorID != 0 }
        return list.sorted { a, b in
            a.isDictation != b.isDictation ? a.isDictation : a.name < b.name
        }
    }

    /// Liste lisible (diagnostic).
    static func connectedDevices() -> [String] {
        devices().map { d in
            "\(d.isDictation ? "🎙 " : "")\(d.name) — vendor_id \(d.vendorID) (0x\(String(d.vendorID, radix: 16))), "
                + "product_id \(d.productID) (0x\(String(d.productID, radix: 16)))"
        }
    }
}
