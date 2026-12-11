import AppKit
import RadWhisperCore

/// Configuration des boutons enregistrée par l'assistant (prioritaire sur config.json).
struct HIDSetupStore: Codable, Equatable {
    var deviceName: String
    var vendorId: Int
    var productId: Int
    var boutons: [String: String]
    var exclusif: Bool

    private static let key = "hid.assistant"

    static func load() -> HIDSetupStore? {
        guard let d = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(HIDSetupStore.self, from: d)
    }

    static func save(_ s: HIDSetupStore?) {
        if let s, let d = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(d, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

/// Assistant « Configurer le micro de dictée » : choix du périphérique, puis
/// « appuyez sur le bouton pour… » action par action.
@MainActor
final class HIDSetupAssistant {
    private let controller: DictationController
    private let learner = HIDManager()
    /// Code de fin de la boîte de dialogue quand un bouton est pressé.
    private static let pressedResponse = NSApplication.ModalResponse(rawValue: 4242)

    init(controller: DictationController) {
        self.controller = controller
    }

    private static let steps: [(HIDManager.Action, String, String)] = [
        (.dicter, "Dicter en maintenant",
         "Maintenez le bouton pendant que vous parlez. Sur un SpeechMike : le bouton Record (●), ou la position LECTURE (▶) du curseur."),
        (.bascule, "Démarrer / arrêter la dictée",
         "Un appui démarre, un autre arrête. Passez si vous avez choisi le bouton précédent."),
        (.champSuivant, "Champ [...] suivant", "Par exemple EOL / ▶▶ ou F2."),
        (.champPrecedent, "Champ [...] précédent", "Par exemple ◀◀ ou F1."),
        (.annuler, "Annuler la dictée en cours", "Par exemple INS/OVR ou F3."),
        (.recoller, "Recoller la dernière dictée", "Par exemple F4."),
    ]

    func run() {
        NSApp.activate(ignoringOtherApps: true)

        // 1. Périphérique
        let devices = HIDManager.devices()
        guard let device = chooseDevice(devices) else { return }

        // 2. Autorisation : sans elle macOS ne transmet pas les boutons
        if !Permissions.inputMonitoring {
            Permissions.requestInputMonitoring()
            let a = NSAlert()
            a.messageText = "Autorisation « Surveillance de l'entrée »"
            a.informativeText = """
                macOS doit autoriser RadWhisper à lire les boutons du micro : \
                Réglages Système ▸ Confidentialité et sécurité ▸ Surveillance de l'entrée ▸ activer RadWhisper. \
                Si les boutons ne réagissent pas ensuite, quittez puis relancez RadWhisper et recommencez.
                """
            a.addButton(withTitle: "Continuer")
            a.addButton(withTitle: "Ouvrir les réglages")
            if a.runModal() == .alertSecondButtonReturn { Permissions.openSettings("Privacy_ListenEvent") }
        }

        // 3. Boutons, un par un
        controller.suspendHID()
        defer { learner.stop(); learner.onLearn = nil; controller.resumeHID() }

        var mapping: [String: String] = [:]
        var anyEvent = false
        var pendingKey: String?
        learner.onLearn = { key, pressed in
            anyEvent = true
            guard pressed, pendingKey == nil, mapping[key] == nil else { return }
            pendingKey = key
            NSApp.stopModal(withCode: Self.pressedResponse)
        }
        guard learner.start(vendorID: device.vendorID, productID: device.productID, exclusive: false, buttons: [:]) else {
            fail("Impossible d'ouvrir « \(device.name) ». Vérifiez l'autorisation « Surveillance de l'entrée », "
                 + "et quittez Philips SpeechControl / SpeechExec s'ils sont ouverts (ils peuvent réserver le micro).")
            return
        }

        for (i, step) in Self.steps.enumerated() {
            pendingKey = nil
            let a = NSAlert()
            a.messageText = "Étape \(i + 1)/\(Self.steps.count) : appuyez sur le bouton du micro pour\n« \(step.1) »"
            a.informativeText = step.2 + (mapping.isEmpty ? "" : "\n\nDéjà associés : \(mapping.count) bouton(s).")
            a.addButton(withTitle: "Passer")
            a.addButton(withTitle: "Abandonner")
            let r = a.runModal()
            if r == .alertSecondButtonReturn { return }
            if r == Self.pressedResponse, let key = pendingKey {
                mapping[key] = step.0.rawValue
                // Laisser le temps de relâcher le bouton avant l'étape suivante
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            }
        }

        guard !mapping.isEmpty else {
            fail(anyEvent
                 ? "Aucun bouton associé."
                 : "Aucun appui reçu de « \(device.name) ». Vérifiez l'autorisation « Surveillance de l'entrée » "
                   + "(puis relancez RadWhisper), et que Philips SpeechControl / SpeechExec sont quittés.")
            return
        }

        HIDSetupStore.save(HIDSetupStore(deviceName: device.name, vendorId: device.vendorID,
                                         productId: device.productID, boutons: mapping, exclusif: false))

        // 4. Micro : proposer celui du périphérique
        offerMicrophone(for: device)

        let names = mapping.values.compactMap { v in Self.steps.first { $0.0.rawValue == v }?.1 }
        controller.hud.show(.done, "« \(device.name) » configuré : \(names.joined(separator: ", "))", autoHide: 4)
    }

    private func chooseDevice(_ devices: [HIDManager.Device]) -> HIDManager.Device? {
        guard !devices.isEmpty else {
            fail("Aucun périphérique USB détecté. Branchez le micro (directement, sans hub si possible) puis recommencez.")
            return nil
        }
        let a = NSAlert()
        a.messageText = "Configurer le micro de dictée"
        a.informativeText = devices.first?.isDictation == true
            ? "Micro détecté. Choisissez-le puis appuyez sur Continuer."
            : "Aucun micro de dictée reconnu automatiquement : choisissez votre micro dans la liste."
        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 26))
        for d in devices { popup.addItem(withTitle: (d.isDictation ? "🎙 " : "") + d.label) }
        a.accessoryView = popup
        a.addButton(withTitle: "Continuer")
        a.addButton(withTitle: "Annuler")
        if HIDSetupStore.load() != nil { a.addButton(withTitle: "Désactiver les boutons") }
        switch a.runModal() {
        case .alertFirstButtonReturn:
            return devices[popup.indexOfSelectedItem]
        case .alertThirdButtonReturn:
            HIDSetupStore.save(nil)
            controller.resumeHID()
            controller.hud.show(.info, "Boutons du micro désactivés", autoHide: 2)
            return nil
        default:
            return nil
        }
    }

    private func offerMicrophone(for device: HIDManager.Device) {
        let tokens = device.name.lowercased().split(separator: " ").map(String.init).filter { $0.count >= 4 }
        guard let mic = controller.availableMicrophones.first(where: { m in
            let l = m.lowercased()
            return tokens.contains { l.contains($0) } || HIDManager.dictationKeywords.contains { l.contains($0) }
        }), controller.microphoneName != mic else { return }
        let a = NSAlert()
        a.messageText = "Utiliser aussi le micro « \(mic) » ?"
        a.informativeText = "Le son sera pris par ce micro plutôt que par celui du Mac (menu ▸ Micro pour changer)."
        a.addButton(withTitle: "Utiliser ce micro")
        a.addButton(withTitle: "Garder le micro actuel")
        if a.runModal() == .alertFirstButtonReturn { controller.selectMicrophone(mic) }
    }

    private func fail(_ message: String) {
        let a = NSAlert()
        a.messageText = "Micro de dictée"
        a.informativeText = message
        a.runModal()
    }
}
