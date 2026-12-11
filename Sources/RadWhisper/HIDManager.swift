import Foundation
import IOKit.hid

/// Boutons d'un micro de dictée USB (Philips SpeechMike, Nuance PowerMic…).
///
/// Chaque bouton est identifié par « page:usage » (en hexadécimal), affiché en
/// mode apprentissage, puis associé à une action dans config.json :
///     "boutons": { "0xff00:0x3": "dicter", "0xff00:0x5": "champ_suivant" }
final class HIDManager {
    enum Action: String {
        case dicter, bascule, champSuivant = "champ_suivant", champPrecedent = "champ_precedent"
        case annuler, recoller
    }

    var onButton: ((Action, Bool) -> Void)?   // (action, pressé)
    /// Mode apprentissage : reçoit chaque élément qui change.
    var onLearn: ((String, Int) -> Void)?

    private var manager: IOHIDManager?
    private var mapping: [String: Action] = [:]

    func start(vendorID: Int, productID: Int, exclusive: Bool, buttons: [String: String]) -> Bool {
        stop()
        mapping = [:]
        for (k, v) in buttons {
            if let a = Action(rawValue: v) { mapping[Self.normalize(k)] = a }
        }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var match: [String: Any] = [kIOHIDVendorIDKey: vendorID]
        if productID != 0 { match[kIOHIDProductIDKey] = productID }
        IOHIDManagerSetDeviceMatching(m, match as CFDictionary)

        let callback: IOHIDValueCallback = { context, _, _, value in
            guard let context else { return }
            let me = Unmanaged<HIDManager>.fromOpaque(context).takeUnretainedValue()
            me.handle(value)
        }
        IOHIDManagerRegisterInputValueCallback(m, callback, Unmanaged.passUnretained(self).toOpaque())
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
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
            IOHIDManagerUnscheduleFromRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(m, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        manager = nil
    }

    static func normalize(_ key: String) -> String {
        let parts = key.lowercased().split(separator: ":").map { p -> String in
            let s = p.trimmingCharacters(in: .whitespaces)
            let v = s.hasPrefix("0x") ? Int(s.dropFirst(2), radix: 16) : Int(s)
            return v.map { String(format: "0x%x", $0) } ?? s
        }
        return parts.joined(separator: ":")
    }

    private func handle(_ value: IOHIDValue) {
        let el = IOHIDValueGetElement(value)
        let page = IOHIDElementGetUsagePage(el)
        let usage = IOHIDElementGetUsage(el)
        let v = IOHIDValueGetIntegerValue(value)
        // Ignore les éléments non boutons (axes, constantes)
        guard usage != 0, usage != 0xFFFFFFFF else { return }
        let key = String(format: "0x%x:0x%x", page, usage)
        if let learn = onLearn {
            learn(key, v)
            return
        }
        guard let action = mapping[key] else { return }
        onButton?(action, v != 0)
    }

    /// Liste des périphériques HID connectés (pour trouver vendor/product id).
    static func connectedDevices() -> [String] {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        IOHIDManagerSetDeviceMatching(m, nil)
        guard let set = IOHIDManagerCopyDevices(m) as? Set<IOHIDDevice> else { return [] }
        return set.compactMap { d in
            func prop(_ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }
            let name = prop(kIOHIDProductKey) as? String ?? "?"
            let vid = prop(kIOHIDVendorIDKey) as? Int ?? 0
            let pid = prop(kIOHIDProductIDKey) as? Int ?? 0
            return "\(name) — vendor_id \(vid) (0x\(String(vid, radix: 16))), product_id \(pid) (0x\(String(pid, radix: 16)))"
        }.sorted()
    }
}
