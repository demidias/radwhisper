import AppKit
import AVFoundation
import RadWhisperCore
import RadWhisperEngine

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let controller = DictationController()
    private let menu = NSMenu()
    private var workshopIfLoaded: WorkshopWindowController?
    private var workshop: WorkshopWindowController {
        if let w = workshopIfLoaded { return w }
        let w = WorkshopWindowController(controller: controller)
        workshopIfLoaded = w
        return w
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        statusItem.menu = menu
        controller.onStateChange = { [weak self] in self?.updateIcon() }
        updateIcon()
        controller.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        workshopIfLoaded?.shutdown()
    }

    private func updateIcon() {
        let name: String
        switch controller.state {
        case .loading: name = "hourglass"
        case .ready: name = "waveform"
        case .recording: name = "mic.fill"
        case .processing: name = "ellipsis.circle"
        case .failed: name = "exclamationmark.triangle"
        }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "RadWhisper")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    // Menu reconstruit à chaque ouverture (historique, état, permissions)
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = controller.settings

        let stateText: String
        switch controller.state {
        case .loading: stateText = "Chargement du modèle…"
        case .ready: stateText = controller.hotkeysActive
            ? "Prêt — maintenir « \(s.raccourcis.dicter) » pour dicter"
            : "Prêt — raccourci inactif : autorisez l'Accessibilité"
        case .recording: stateText = "Écoute…"
        case .processing: stateText = "Transcription…"
        case .failed(let m): stateText = "Erreur : \(m)"
        }
        menu.addItem(disabled(stateText))
        menu.addItem(.separator())

        menu.addItem(item(controller.state == .recording ? "Arrêter la dictée" : "Démarrer une dictée",
                          #selector(toggleRecording)))
        let streaming = item("Dictée au fil de l'eau (insertion à chaque pause)", #selector(toggleStreaming))
        streaming.state = controller.streamingActive ? .on : .off
        menu.addItem(streaming)
        let llm = item("Mise en forme par LLM local (niveau 2)", #selector(toggleLLM))
        llm.state = controller.llmActive ? .on : .off
        menu.addItem(llm)
        // Micro
        let micItem = NSMenuItem(title: "Micro : \(controller.microphoneName ?? "par défaut du système")",
                                 action: nil, keyEquivalent: "")
        let mic = NSMenu()
        let def = item("Micro par défaut du système", #selector(selectMicrophone(_:)))
        def.representedObject = ""
        def.state = controller.microphoneName == nil ? .on : .off
        mic.addItem(def)
        mic.addItem(.separator())
        for name in controller.availableMicrophones {
            let it = item(name, #selector(selectMicrophone(_:)))
            it.representedObject = name
            it.state = controller.microphoneName == name ? .on : .off
            mic.addItem(it)
        }
        mic.addItem(.separator())
        mic.addItem(item("Tester le micro (3 s)…", #selector(testMicrophone)))
        micItem.submenu = mic
        menu.addItem(micItem)
        // Réduction du bruit
        let noiseItem = NSMenuItem(title: "Réduction du bruit : \(controller.noiseReduction.label)", action: nil, keyEquivalent: "")
        let nm = NSMenu()
        for st in AudioCleanup.Strength.allCases where st != .deepfilter || DeepFilter.isAvailable {
            let it = item(st.label, #selector(selectNoise(_:)))
            it.representedObject = st.rawValue
            it.state = controller.noiseReduction == st ? .on : .off
            nm.addItem(it)
        }
        nm.addItem(.separator())
        nm.addItem(item("Comparer sur mes enregistrements (atelier)…", #selector(openData)))
        nm.addItem(disabled("Passe-haut et normalisation : config.json ▸ audio"))
        noiseItem.submenu = nm
        menu.addItem(noiseItem)

        // IA externe (API Claude) : uniquement à la demande
        let cloudItem = NSMenuItem(title: "IA externe (Claude)", action: nil, keyEquivalent: "")
        let cm = NSMenu()
        if !s.iaExterne.actif {
            cm.addItem(disabled("Désactivée dans config.json (ia_externe.actif)"))
        } else {
            cm.addItem(disabled(APIKeyStore.isConfigured ? "Clé API configurée · \(s.iaExterne.modele)" : "Aucune clé API"))
            let each = item(controller.streamingActive
                            ? "Corriger chaque dictée (sans effet au fil de l'eau)"
                            : "Corriger et mettre en forme chaque dictée", #selector(toggleCloudDictation))
            each.state = controller.cloudDictationActive ? .on : .off
            cm.addItem(each)
            cm.addItem(item("Corriger la sélection (\(s.raccourcis.corrigerSelection))", #selector(correctSelection)))
            cm.addItem(.separator())
            // Personnalisation envoyée avec chaque demande
            let nInstr = CloudPrompts.parseInstructions(ConfigStore.loadInstructionsText()).count
            let nTerms = s.iaExterne.envoyerLexique ? controller.config.lexicon.terms.count : 0
            let nModels = s.iaExterne.exemplesStyle > 0
                ? TrainingStore(root: ConfigStore.trainingDirectory).loadCorpus().filter { $0.modeleStyle == true }.count : 0
            cm.addItem(disabled("Personnalisation : \(nInstr) consigne(s) · \(nTerms) terme(s) · \(nModels) modèle(s) de style"))
            cm.addItem(item("Consignes personnelles…", #selector(editInstructions)))
            cm.addItem(item("Modèles de style (atelier ▸ Comptes rendus ▸ ★)…", #selector(openCorpus)))
            cm.addItem(.separator())
            cm.addItem(item("Générer / améliorer des comptes rendus (atelier)…", #selector(openWorkshop)))
        }
        cm.addItem(.separator())
        cm.addItem(item("Clé API…", #selector(editAPIKey)))
        cloudItem.submenu = cm
        menu.addItem(cloudItem)

        let toggle = item("Mode bascule (au lieu de maintenir)", #selector(showModeHelp))
        toggle.state = s.raccourcis.mode == "bascule" ? .on : .off
        menu.addItem(toggle)

        // Modèle de reconnaissance : base ou personnalisé (atelier)
        let modelItem = NSMenuItem(title: "Modèle de reconnaissance", action: nil, keyEquivalent: "")
        let mm = NSMenu()
        let baseItem = item("Modèle de base (\(s.stt.modele))", #selector(selectModel(_:)))
        baseItem.state = controller.activeModel == s.stt.modele ? .on : .off
        mm.addItem(baseItem)
        let personal = ModelCatalog.personalModels()
        if !personal.isEmpty { mm.addItem(.separator()) }
        for p in personal {
            let it = item("\(p.name)" + (p.report.map { "  —  \($0.summary)" } ?? ""), #selector(selectModel(_:)))
            it.representedObject = p.name
            it.state = controller.activeModel == p.name ? .on : .off
            mm.addItem(it)
        }
        mm.addItem(.separator())
        mm.addItem(item("Entraîner un modèle personnalisé…", #selector(openTraining)))
        modelItem.submenu = mm
        menu.addItem(modelItem)
        menu.addItem(.separator())

        // Historique
        let histItem = NSMenuItem(title: "Historique (\(controller.history.entries.count))", action: nil, keyEquivalent: "")
        let hist = NSMenu()
        if controller.history.entries.isEmpty {
            hist.addItem(disabled("Aucune dictée"))
        } else {
            let f = DateFormatter()
            f.timeStyle = .short
            for e in controller.history.entries {
                let preview = e.text.replacingOccurrences(of: "\n", with: " ⏎ ").prefix(70)
                let it = item("\(f.string(from: e.date))  \(e.inserted ? "" : "⚠︎ ")\(preview)", #selector(copyHistory(_:)))
                it.representedObject = e.text
                it.toolTip = "Cliquer pour copier dans le presse-papiers"
                hist.addItem(it)
            }
            hist.addItem(.separator())
            hist.addItem(item("Effacer l'historique", #selector(clearHistory)))
        }
        histItem.submenu = hist
        menu.addItem(histItem)
        menu.addItem(item("Re-coller la dernière dictée (\(s.raccourcis.recoller))", #selector(repaste)))

        // Modèles
        let macrosItem = NSMenuItem(title: "Modèles (\(controller.config.macros.macros.count))", action: nil, keyEquivalent: "")
        let macros = NSMenu()
        for m in controller.config.macros.macros {
            let it = item(m.name, #selector(insertMacro(_:)))
            it.representedObject = m.name
            macros.addItem(it)
        }
        if macros.items.isEmpty { macros.addItem(disabled("Aucun modèle")) }
        macrosItem.submenu = macros
        menu.addItem(macrosItem)
        menu.addItem(.separator())

        menu.addItem(item("Atelier d'entraînement…", #selector(openWorkshop)))
        menu.addItem(item(controller.keepDictations
                          ? "Ajouter le compte rendu corrigé sélectionné à l'entraînement"
                          : "Comptes rendus corrigés ailleurs : garder mes dictées…",
                          #selector(addSelectionToTraining)))
        menu.addItem(item("Vitesse : \(controller.speedOverride == nil ? "réglage par défaut" : "réglage optimisé") — optimiser…",
                          #selector(openTraining)))
        menu.addItem(.separator())
        let speller = controller.config.lexicon.speller
        menu.addItem(item(s.postprocess.orthographeMedicale
                          ? "Orthographe médicale (\(speller.count) termes) : dictionnaire personnel…"
                          : "Orthographe médicale désactivée (config.json) : dictionnaire personnel…",
                          #selector(openUserDictionary)))
        let homo = item("Correction des homophones (et/est, a/à, ou/où…)", #selector(toggleHomophones))
        homo.state = controller.homophonesEnabled && s.postprocess.homophones ? .on : .off
        homo.isEnabled = s.postprocess.homophones
        menu.addItem(homo)
        menu.addItem(item("Ouvrir le dossier de configuration", #selector(openConfig)))
        menu.addItem(item("Recharger la configuration", #selector(reload)))

        // Micro de dictée USB (SpeechMike, PowerMic…)
        let saved = HIDSetupStore.load()
        menu.addItem(item(saved.map { "Micro de dictée : \($0.deviceName) (\($0.boutons.count) bouton(s))…" }
                          ?? "Configurer le micro de dictée (SpeechMike, PowerMic)…", #selector(setupHID)))
        let hidAdv = NSMenuItem(title: "Micro de dictée : diagnostic", action: nil, keyEquivalent: "")
        let ha = NSMenu()
        ha.addItem(item(controller.isLearningHID ? "Terminer l'identification des boutons"
                                                 : "Afficher les codes des boutons pressés", #selector(toggleHIDLearning)))
        ha.addItem(item("Périphériques USB/HID connectés…", #selector(listHID)))
        hidAdv.submenu = ha
        menu.addItem(hidAdv)

        let perms = NSMenuItem(title: "Autorisations", action: nil, keyEquivalent: "")
        let pm = NSMenu()
        for line in Permissions.summary.split(separator: "\n") { pm.addItem(disabled(String(line))) }
        pm.addItem(.separator())
        pm.addItem(item("Ouvrir Accessibilité…", #selector(openAccessibility)))
        pm.addItem(item("Ouvrir Micro…", #selector(openMicrophone)))
        pm.addItem(item("Ouvrir Surveillance de l'entrée…", #selector(openInputMonitoring)))
        perms.submenu = pm
        menu.addItem(perms)
        menu.addItem(.separator())
        menu.addItem(item("Quitter RadWhisper", #selector(quit), key: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let it = NSMenuItem(title: title, action: action, keyEquivalent: key)
        it.target = self
        return it
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let it = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        it.isEnabled = false
        return it
    }

    // MARK: - Actions du menu

    @objc private func toggleRecording() { controller.toggleRecordingFromMenu() }
    @objc private func toggleLLM() { controller.llmOverride = !controller.llmActive }
    @objc private func repaste() { controller.repasteLast() }
    @objc private func clearHistory() { controller.clearHistory() }
    @objc private func reload() { controller.reloadConfig() }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func showModeHelp() {
        controller.hud.show(.info, "Modifiez \"mode\" dans config.json (\"maintenir\" ou \"bascule\") puis rechargez", autoHide: 4)
    }

    @objc private func copyHistory(_ sender: NSMenuItem) {
        if let t = sender.representedObject as? String { controller.copyToClipboard(t) }
    }

    @objc private func insertMacro(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let m = controller.config.macros.macros.first(where: { $0.name == name }) else { return }
        // Laisse le menu se fermer et l'app précédente reprendre le focus
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200)) { self.controller.insertMacro(m) }
    }

    @objc private func openWorkshop() { workshop.show() }
    @objc private func openCorpus() { workshop.show(tab: .corpus) }
    @objc private func openData() { workshop.show(tab: .data) }
    @objc private func openTraining() { workshop.show(tab: .training) }

    @objc private func selectMicrophone(_ sender: NSMenuItem) {
        controller.selectMicrophone(sender.representedObject as? String ?? "")
    }

    @objc private func toggleStreaming() {
        controller.setStreaming(!controller.streamingActive)
    }

    @objc private func toggleCloudDictation() {
        let on = !controller.cloudDictationActive
        controller.cloudOverride = on
        controller.hud.show(.info, on ? "Chaque dictée sera corrigée par l'IA externe (texte envoyé à l'API)"
                                      : "Correction par l'IA externe désactivée", autoHide: 2.5)
    }

    @objc private func correctSelection() {
        // Laisse le menu se fermer et l'application précédente reprendre le focus
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { self.controller.correctSelection() }
    }

    @objc private func editAPIKey() {
        let alert = NSAlert()
        alert.messageText = "Clé API de l'IA externe (Anthropic)"
        alert.informativeText = """
            Créez une clé sur console.anthropic.com (rubrique API Keys). Elle est rangée dans le \
            Trousseau macOS, jamais dans les fichiers de configuration.
            Seul le texte des actions que vous demandez est envoyé ; l'audio ne l'est jamais.
            """
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = APIKeyStore.isConfigured ? "•••••• (clé enregistrée)" : "sk-ant-…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Enregistrer")
        alert.addButton(withTitle: "Annuler")
        if APIKeyStore.isConfigured { alert.addButton(withTitle: "Supprimer la clé") }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if APIKeyStore.save(field.stringValue) {
                controller.hud.show(.done, "Clé API enregistrée", autoHide: 1.5)
            } else if !field.stringValue.isEmpty {
                controller.hud.show(.warning, "Impossible d'enregistrer la clé dans le Trousseau", autoHide: 3)
            }
        case .alertThirdButtonReturn:
            APIKeyStore.delete()
            controller.hud.show(.info, "Clé API supprimée", autoHide: 1.5)
        default:
            break
        }
    }
    @objc private func editInstructions() {
        let alert = NSAlert()
        alert.messageText = "Consignes personnelles pour l'IA externe"
        alert.informativeText = """
            Une consigne par ligne (style, abréviations, mise en page…). Elles s'appliquent à la \
            correction des dictées, à l'amélioration et à la génération de comptes rendus. \
            Les lignes commençant par # sont ignorées. Les règles de sécurité (ne rien ajouter, \
            ne rien retirer) restent prioritaires.
            """
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 0, width: 480, height: 220)
        scroll.borderType = .bezelBorder
        let tv = scroll.documentView as! NSTextView
        tv.font = .systemFont(ofSize: 13)
        tv.isRichText = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.string = ConfigStore.loadInstructionsText()
        alert.accessoryView = scroll
        alert.addButton(withTitle: "Enregistrer")
        alert.addButton(withTitle: "Annuler")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = tv
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try ConfigStore.saveInstructionsText(tv.string)
            let n = CloudPrompts.parseInstructions(tv.string).count
            controller.hud.show(.done, "\(n) consigne(s) enregistrée(s)", autoHide: 1.5)
        } catch {
            controller.hud.show(.warning, "Enregistrement impossible : \(error.localizedDescription)", autoHide: 3)
        }
    }
    @objc private func selectModel(_ sender: NSMenuItem) {
        controller.selectModel(sender.representedObject as? String)
    }

    @objc private func addSelectionToTraining() {
        guard controller.keepDictations else {
            workshop.show(tab: .dictation)
            return
        }
        Task { @MainActor in
            guard let text = await controller.selectedTextInFrontApp() else {
                let a = NSAlert()
                a.messageText = "Sélectionnez d'abord le compte rendu corrigé"
                a.informativeText = "Dans votre traitement de texte ou votre logiciel de compte rendu, sélectionnez le texte (Cmd+A), puis choisissez à nouveau ce menu."
                a.runModal()
                return
            }
            workshop.importCorrected(text)
        }
    }

    @objc private func toggleHomophones() {
        controller.homophonesEnabled.toggle()
    }

    @objc private func openUserDictionary() {
        ConfigStore.installDefaultsIfNeeded()
        NSWorkspace.shared.open(ConfigStore.userDictionaryURL)
        controller.hud.show(.info, "Un terme par ligne ; puis menu ▸ Recharger la configuration", autoHide: 4)
    }

    @objc private func openConfig() {
        ConfigStore.installDefaultsIfNeeded()
        NSWorkspace.shared.open(ConfigStore.directory)
    }

    private var testPlayer: AVAudioPlayer?

    @objc private func testMicrophone() {
        Task { @MainActor in
            guard let result = await controller.testMicrophone() else {
                controller.hud.show(.info, "Terminez la dictée en cours avant le test", autoHide: 2)
                return
            }
            let alert = NSAlert()
            NSApp.activate(ignoringOtherApps: true)
            switch result {
            case .failure(let error):
                alert.messageText = "Le micro n'a pas pu démarrer"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            case .success(let t):
                func db(_ v: Float) -> String { v <= 0 ? "silence" : String(format: "%.0f dB", 20 * log10(v)) }
                let peaks = t.stats.channelPeaks.enumerated().map { "canal \($0.offset + 1) : \(db($0.element))" }
                    .joined(separator: ", ")
                let rms = DictationController.rms(t.raw)
                alert.messageText = t.stats.isSilent ? "Aucun son reçu du micro" : "Le micro fonctionne"
                var info = """
                    Micro : \(t.stats.device)
                    Format : \(Int(t.stats.sampleRate)) Hz, \(t.stats.channels) canal(aux)
                    Crête : \(peaks)
                    Niveau moyen : \(db(rms))
                    """
                if t.stats.isSilent {
                    info += """


                        Le micro est ouvert mais ne transmet que du silence. Vérifiez :
                        • que le micro n'est pas coupé (touche ou réglage du micro) ;
                        • Réglages Système ▸ Son ▸ Entrée : le niveau bouge-t-il quand vous parlez ?
                        • Réglages Système ▸ Confidentialité ▸ Micro : RadWhisper autorisé ;
                        • que Philips SpeechControl / SpeechExec sont quittés.
                        """
                } else if rms < 0.003 {
                    info += "\n\nNiveau très faible : rapprochez le micro ou montez le volume d'entrée (Réglages ▸ Son ▸ Entrée)."
                }
                alert.informativeText = info
                alert.addButton(withTitle: "OK")
                if !t.stats.isSilent {
                    alert.addButton(withTitle: "Réécouter (brut)")
                    alert.addButton(withTitle: "Réécouter (nettoyé)")
                }
                while true {
                    let r = alert.runModal()
                    let audio: [Float]
                    if r == .alertSecondButtonReturn { audio = t.raw }
                    else if r == .alertThirdButtonReturn { audio = t.cleaned }
                    else { break }
                    testPlayer = try? AVAudioPlayer(data: WAVFile.encode(audio))
                    testPlayer?.play()
                }
            }
        }
    }

    @objc private func selectNoise(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let st = AudioCleanup.Strength(rawValue: raw) else { return }
        controller.selectNoiseReduction(st)
    }

    @objc private func setupHID() {
        if controller.isLearningHID { controller.stopHIDLearning() }
        HIDSetupAssistant(controller: controller).run()
    }

    @objc private func toggleHIDLearning() {
        controller.isLearningHID ? controller.stopHIDLearning() : controller.startHIDLearning()
    }

    @objc private func listHID() {
        let alert = NSAlert()
        alert.messageText = "Périphériques HID connectés"
        alert.informativeText = HIDManager.connectedDevices().joined(separator: "\n")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    @objc private func openAccessibility() { Permissions.openSettings("Privacy_Accessibility") }
    @objc private func openMicrophone() { Permissions.openSettings("Privacy_Microphone") }
    @objc private func openInputMonitoring() { Permissions.openSettings("Privacy_ListenEvent") }
}
