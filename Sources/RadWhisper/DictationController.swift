import AppKit
import RadWhisperCore
import RadWhisperEngine

/// Correcteur orthographique français du système : un mot qu'il connaît
/// n'est jamais « corrigé » par le dictionnaire médical (cote ≠ côte).
@MainActor
enum FrenchSpelling {
    static let language: String? = NSSpellChecker.shared.availableLanguages.first { $0.hasPrefix("fr") }

    static func isCommon(_ word: String) -> Bool {
        guard let language else { return false }
        let r = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                                                    inSpellDocumentWithTag: 0, wordCount: nil)
        return r.location == NSNotFound
    }
}

/// Chef d'orchestre : écoute → transcription → post-traitement → insertion.
@MainActor
final class DictationController {
    enum State: Equatable { case loading, ready, recording, processing, failed(String) }

    private(set) var state: State = .loading {
        didSet {
            hotkeys.recording = state == .recording
            onStateChange?()
        }
    }
    var onStateChange: (() -> Void)?

    private(set) var config: LoadedConfig
    private(set) var history: DictationHistory
    /// Niveau 2 forcé depuis le menu (nil = selon config / profil)
    var llmOverride: Bool?

    let hud = HUDController()
    private let recorder = AudioRecorder()
    private let transcriber = Transcriber()
    private let injector = TextInjector()
    private let hotkeys = HotkeyManager()
    private let hid = HIDManager()

    private var targetApp: NSRunningApplication?
    private var recordStart = Date()
    private var lastInjection: (pid: pid_t, text: String, date: Date)?
    private var learningHID = false

    init() {
        ConfigStore.commonWordChecker = { word in
            guard Thread.isMainThread else { return false }
            return MainActor.assumeIsolated { FrenchSpelling.isCommon(word) }
        }
        config = ConfigStore.load()
        history = DictationHistory(capacity: config.settings.general.tailleHistorique)
    }

    var settings: AppSettings { config.settings }
    var llmActive: Bool { llmOverride ?? settings.llm.actif }

    // MARK: - Démarrage

    func start() {
        if !Permissions.accessibility { Permissions.requestAccessibility() }
        Permissions.requestMicrophone { ok in
            if !ok { self.hud.show(.warning, "Accès au micro refusé — Réglages Système ▸ Confidentialité ▸ Micro", autoHide: 6) }
        }

        hotkeys.onAction = { [weak self] in self?.handle($0) }
        applyRuntimeSettings()

        for w in config.warnings { hud.show(.warning, w, autoHide: 8) }
        loadModel()
    }

    /// Raccourcis, micro et HID (appelé au démarrage et au rechargement).
    private func applyRuntimeSettings() {
        let invalid = hotkeys.configure(settings.raccourcis)
        if !invalid.isEmpty { hud.show(.warning, "Raccourci(s) invalide(s) : \(invalid.joined(separator: ", "))", autoHide: 6) }
        startHotkeysOrWaitForPermission()
        recorder.configure(deviceSubstring: microphoneSetting,
                           alwaysOn: settings.audio.toujoursOuvert, prerollMs: settings.audio.prerollMs)
        recorder.cleanup = settings.audio.cleanupOptions(strength: noiseOverride)
        startHID()
    }

    /// Sans l'autorisation Accessibilité, le raccourci ne peut pas être
    /// intercepté. Plutôt que d'exiger un redémarrage, on réessaie toutes les
    /// 2 s jusqu'à ce que l'utilisateur l'accorde.
    private var permissionTimer: Timer?

    private func startHotkeysOrWaitForPermission() {
        permissionTimer?.invalidate()
        if Permissions.accessibility && hotkeys.start() {
            hotkeysActive = true
            return
        }
        hotkeysActive = false
        Log.app.error("Accessibilité non accordée : raccourcis inactifs, nouvel essai toutes les 2 s")
        hud.show(.warning, "Autorisez RadWhisper dans Réglages ▸ Confidentialité et sécurité ▸ Accessibilité", autoHide: 12)
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, Permissions.accessibility, self.hotkeys.start() else { return }
                t.invalidate()
                self.hotkeysActive = true
                Log.app.info("Accessibilité accordée : raccourcis actifs")
                if self.state != .loading {
                    self.hud.show(.done, "Raccourcis actifs — maintenez « \(self.settings.raccourcis.dicter) » pour dicter", autoHide: 3)
                }
                self.onStateChange?()
            }
        }
    }

    /// Vrai quand le raccourci de dictée est opérationnel.
    private(set) var hotkeysActive = false

    /// Réglages HID effectifs : ceux de l'assistant (UserDefaults) s'il a été
    /// utilisé, sinon ceux de config.json.
    var hidSettings: AppSettings.HID {
        guard let saved = HIDSetupStore.load() else { return settings.hid }
        var h = settings.hid
        h.actif = true
        h.vendorId = saved.vendorId
        h.productId = saved.productId
        h.boutons = saved.boutons
        h.exclusif = saved.exclusif
        return h
    }

    /// Faux pendant l'assistant de configuration (les boutons ne dictent pas).
    private var hidSuspended = false

    func suspendHID() { hidSuspended = true; hid.stop() }
    func resumeHID() { hidSuspended = false; startHID() }

    private func startHID() {
        hid.stop()
        let h = hidSettings
        guard !hidSuspended, h.actif || learningHID else { return }
        hid.onButton = { [weak self] action, pressed in self?.handleHID(action, pressed) }
        if !hid.start(vendorID: h.vendorId, productID: h.productId, exclusive: h.exclusif, buttons: h.boutons) {
            Permissions.requestInputMonitoring()
        }
    }

    private func loadModel() {
        state = .loading
        hud.show(.loading, "Chargement du modèle de reconnaissance…")
        let s = settings.stt
        let model = ModelCatalog.activeModel(configured: s.modele)
        activeModel = model
        let compute = currentCompute
        let t0 = Date()
        // Étape courante + temps écoulé, rafraîchis chaque seconde
        final class Box: @unchecked Sendable { var text = "Chargement du modèle de reconnaissance…" }
        let step = Box()
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.state == .loading else { return }
                self.hud.show(.loading, "\(step.text) (\(Int(Date().timeIntervalSince(t0))) s)")
            }
        }
        let previous = loadTask
        loadTask = Task {
            defer { timer.invalidate() }
            _ = await previous?.value  // un seul chargement à la fois
            do {
                try await transcriber.load(model: model, offline: s.horsLigne, compute: compute) { p in
                    let text: String
                    switch p {
                    case .downloading(let f):
                        text = String(format: "Téléchargement du modèle (1re fois, ~1,6 Go) : %.0f %%", f * 100)
                    case .compiling:
                        text = "Optimisation du modèle pour la puce (1re fois : quelques minutes)…"
                    case .warmingUp:
                        text = "Préparation…"
                    }
                    if case .downloading = p {} else { Log.app.info("Modèle : \(text, privacy: .public)") }
                    DispatchQueue.main.async { step.text = text }
                }
                guard activeModel == model else { return }  // remplacé entre-temps
                state = .ready
                let secs = Date().timeIntervalSince(t0)
                Log.app.info("Modèle \(model, privacy: .public) prêt en \(Int(secs), privacy: .public) s")
                hud.show(.done, hotkeysActive
                         ? String(format: "RadWhisper prêt (%.0f s)", secs)
                         : "Modèle prêt — autorisez encore l'Accessibilité pour le raccourci",
                         autoHide: hotkeysActive ? 2 : 8)
            } catch {
                guard activeModel == model else { return }
                if model != s.modele {
                    // Modèle personnalisé illisible : retour au modèle de base
                    Log.app.error("Modèle \(model, privacy: .public) inutilisable : \(error.localizedDescription, privacy: .public)")
                    ModelCatalog.setActive(nil)
                    loadModel()
                    hud.show(.warning, "Modèle « \(model) » inutilisable — retour au modèle de base", autoHide: 8)
                    return
                }
                state = .failed(error.localizedDescription)
                Log.app.error("Échec du chargement du modèle : \(error.localizedDescription, privacy: .public)")
                hud.show(.warning, "Échec du chargement : \(error.localizedDescription)", autoHide: 15)
            }
        }
    }

    /// Modèle de reconnaissance chargé (config.json ou modèle personnalisé).
    private(set) var activeModel = ""
    private var loadTask: Task<Void, Never>?

    /// Choisit le modèle (nil = celui de config.json) et le recharge.
    func selectModel(_ name: String?) {
        ModelCatalog.setActive(name)
        let next = ModelCatalog.activeModel(configured: settings.stt.modele)
        if next != activeModel || state != .ready { loadModel() }
    }

    /// Réapprend le correcteur d'homophones (corpus ou exemples modifiés).
    func refreshHomophones() {
        config.lexicon.homophones = ConfigStore.loadHomophones()
    }

    var homophonesEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: ConfigStore.homophonesDisabledKey) }
        set {
            UserDefaults.standard.set(!newValue, forKey: ConfigStore.homophonesDisabledKey)
            refreshHomophones()
            hud.show(.info, newValue ? "Correction des homophones activée" : "Correction des homophones désactivée", autoHide: 2)
        }
    }

    func reloadConfig() {
        let oldModel = settings.stt.modele
        let oldCompute = currentCompute
        config = ConfigStore.load()
        history.capacity = settings.general.tailleHistorique
        applyRuntimeSettings()
        if (settings.stt.modele != oldModel && ModelCatalog.activeModel(configured: settings.stt.modele) != activeModel)
            || currentCompute != oldCompute {
            loadModel()
        } else {
            hud.show(.info, config.warnings.first ?? "Configuration rechargée", autoHide: 2)
        }
    }

    // MARK: - Actions

    private func handle(_ a: HotkeyManager.Action) {
        // Atelier d'entraînement au premier plan : la touche de dictée lui revient
        if let h = workshopHotkey, NSApp.isActive {
            switch a {
            case .dictateDown: h(.down); return
            case .dictateUp: h(.up); return
            case .dictateAbort, .cancel: h(.cancel); return
            default: break
            }
        }
        let toggle = settings.raccourcis.mode == "bascule"
        switch a {
        case .dictateDown:
            if toggle { state == .recording ? stopRecording() : startRecording() } else { startRecording() }
        case .dictateUp:
            if !toggle { stopRecording() }
        case .dictateAbort, .cancel:
            cancelRecording()
        case .nextField:
            if !AccessibilityBridge.selectField(forward: true) { hud.show(.info, "Aucun champ [...] accessible ici", autoHide: 1.5) }
        case .previousField:
            if !AccessibilityBridge.selectField(forward: false) { hud.show(.info, "Aucun champ [...] accessible ici", autoHide: 1.5) }
        case .repaste:
            repasteLast()
        case .correctSelection:
            correctSelection()
        }
    }

    private func handleHID(_ action: HIDManager.Action, _ pressed: Bool) {
        if let h = workshopHotkey, NSApp.isActive {
            if action == .dicter { h(pressed ? .down : .up); return }
            if action == .bascule, pressed { h(.toggle); return }
        }
        switch action {
        case .dicter: pressed ? startRecording() : stopRecording()
        case .bascule: if pressed { state == .recording ? stopRecording() : startRecording() }
        case .champSuivant: if pressed { handle(.nextField) }
        case .champPrecedent: if pressed { handle(.previousField) }
        case .annuler: if pressed { cancelRecording() }
        case .recoller: if pressed { repasteLast() }
        }
    }

    func toggleRecordingFromMenu() {
        state == .recording ? stopRecording() : startRecording()
    }

    private func startRecording() {
        switch state {
        case .loading:
            hud.show(.loading, "Modèle en cours de chargement…", autoHide: 1.5)
            return
        case .failed(let m):
            hud.show(.warning, m, autoHide: 4)
            return
        case .ready: break
        case .recording, .processing: return
        }
        targetApp = NSWorkspace.shared.frontmostApplication
        do {
            try recorder.begin()
        } catch {
            hud.show(.warning, error.localizedDescription, autoHide: 4)
            return
        }
        recordStart = Date()
        state = .recording
        if settings.general.sons { NSSound(named: "Tink")?.play() }
        hud.show(.listening, "")
        hud.startLevel { [recorder] in recorder.level }
        if streamingActive { startStream() }
    }

    private func cancelRecording() {
        guard state == .recording else { return }
        recorder.cancel()
        if let st = stream {
            stream = nil
            st.timer?.invalidate()
            if !st.text.isEmpty {
                // Phrases déjà insérées : elles restent (Cmd+Z dans l'application)
                history.add(.init(text: st.text, appName: st.target?.localizedName, inserted: !st.blocked))
            }
        }
        state = .ready
        hud.hide()
    }

    private func stopRecording() {
        guard state == .recording else { return }
        if stream != nil { stopStream(); return }
        let audio = recorder.end()
        hud.stopLevel()
        if settings.general.sons { NSSound(named: "Pop")?.play() }

        let duration = Double(audio.count) / 16_000
        guard duration >= settings.stt.dureeMin else {
            state = .ready
            hud.hide()
            return
        }
        if recorder.lastStats.isSilent {
            state = .ready
            hud.show(.warning, "Aucun son reçu de « \(recorder.lastStats.device) » : menu ▸ Micro ▸ Tester le micro…", autoHide: 5)
            return
        }
        guard Self.rms(audio) >= Float(settings.stt.seuilSilence) else {
            state = .ready
            hud.show(.info, "Rien entendu", autoHide: 1.2)
            return
        }
        state = .processing
        hud.show(.transcribing, "Transcription…")
        let target = targetApp
        let releasedAt = Date()
        let rawCapture = keepDictations ? recorder.lastRaw : []
        Task { await process(audio, raw: rawCapture, target: target, releasedAt: releasedAt) }
    }

    static func rms(_ a: [Float]) -> Float {
        guard !a.isEmpty else { return 0 }
        var s: Float = 0
        for x in a { s += x * x }
        return sqrt(s / Float(a.count))
    }

    // MARK: - Traitement

    private func process(_ audio: [Float], raw rawCapture: [Float] = [], target: NSRunningApplication?,
                         releasedAt: Date) async {
        defer { state = .ready }
        let s = settings
        let raw: String
        do {
            let prompt = whisperPrompt
            raw = try await transcriber.transcribe(audio, language: s.stt.langue, prompt: prompt)
        } catch {
            hud.show(.warning, error.localizedDescription, autoHide: 4)
            return
        }
        if s.general.journaliserTexte { Log.app.info("Brut : \(raw, privacy: .private)") }

        // 1. Modèle (macro) ?
        if let match = config.macros.match(raw) {
            switch match {
            case .macro(let m):
                insert(m.body, target: target, releasedAt: releasedAt, isMacro: true)
            case .notFound(let q):
                hud.show(.warning, "Modèle introuvable : « \(q) »", autoHide: 3)
            }
            return
        }

        // 2. Niveau 1
        var eff = s.effective(for: target?.bundleIdentifier)
        if let o = llmOverride { eff.llmEnabled = o }
        let pipeline = TextPipeline(lexicon: config.lexicon)
        var text = pipeline.process(raw, settings: eff)
        guard !text.isEmpty else {
            hud.show(.info, "Rien entendu", autoHide: 1.2)
            return
        }

        // 3a. IA externe (si demandé : menu, config ou profil)
        var cloudDone = false
        if s.iaExterne.actif && (cloudOverride ?? eff.cloudEnabled) {
            hud.show(.refining, "Correction par l'IA externe…")
            do {
                let client = try CloudAIClient(settings: s.iaExterne)
                let ctx = ConfigStore.cloudContext(settings: s.iaExterne, lexicon: config.lexicon, for: text)
                let out = try await client.correct(text, style: eff.style, guarded: s.iaExterne.gardeFous, context: ctx)
                if out.accepted {
                    text = pipeline.finalize(out.text, settings: eff)
                    cloudDone = true
                } else {
                    hud.show(.warning, "Correction IA ignorée : \(out.reason ?? "?")", autoHide: 2)
                }
            } catch {
                hud.show(.warning, "IA externe : \(error.localizedDescription)", autoHide: 3)
            }
        }

        // 3b. Niveau 2 local (optionnel)
        if eff.llmEnabled && !cloudDone {
            hud.show(.refining, "Mise en forme…")
            do {
                let r = try TextRefiner(urlString: s.llm.url, model: s.llm.modele, timeout: s.llm.timeoutS)
                let out = try await r.refine(text, style: eff.style, guarded: s.llm.gardeFous)
                if out.accepted {
                    text = pipeline.finalize(out.text, settings: eff)
                } else {
                    hud.show(.warning, "LLM ignoré : \(out.reason ?? "?")", autoHide: 2)
                }
            } catch {
                hud.show(.warning, "LLM indisponible : \(error.localizedDescription)", autoHide: 3)
            }
        }

        // 4. Contexte du curseur, puis insertion
        let before = cursorContext(target: target)
        text = pipeline.adaptToCursor(text, before: before, settings: eff)
        insert(text, target: target, releasedAt: releasedAt, isMacro: false)
        if !rawCapture.isEmpty {
            archiveDictation(rawCapture, segments: [.init(debut: 0, fin: rawCapture.count, brut: raw, texte: text)],
                             app: target?.localizedName)
        }
    }

    // MARK: - Dictées gardées (comptes rendus corrigés dans un autre logiciel)

    /// Garder l'audio et le texte de chaque dictée quelques jours, pour les
    /// associer au compte rendu corrigé ailleurs (atelier).
    var keepDictations: Bool {
        get { UserDefaults.standard.bool(forKey: "atelier.garderDictees") }
        set {
            UserDefaults.standard.set(newValue, forKey: "atelier.garderDictees")
            if !newValue { trainingStore.purgeArchivedDictations(olderThanDays: 0) }
        }
    }

    /// Durée de conservation des dictées gardées (jours).
    var keepDictationDays: Int {
        get { max(1, UserDefaults.standard.object(forKey: "atelier.garderJours") as? Int ?? 7) }
        set { UserDefaults.standard.set(max(1, min(30, newValue)), forKey: "atelier.garderJours") }
    }

    let trainingStore = TrainingStore(root: ConfigStore.trainingDirectory)

    private func archiveDictation(_ raw: [Float], segments: [ArchivedDictation.Segment], app: String?) {
        guard keepDictations, !segments.isEmpty else { return }
        let d = ArchivedDictation(duree: Double(raw.count) / 16_000, application: app, segments: segments)
        let store = trainingStore
        let days = keepDictationDays
        Task.detached(priority: .utility) {
            try? store.archiveDictation(d, audio: raw)
            store.purgeArchivedDictations(olderThanDays: days)
        }
    }

    /// Texte avant le curseur : via l'accessibilité, sinon d'après la dernière
    /// insertion dans la même application (moins de 2 minutes).
    private func cursorContext(target: NSRunningApplication?) -> String? {
        if settings.injection.contexteCurseur, let b = AccessibilityBridge.textBeforeCursor() { return b }
        if let last = lastInjection, last.pid == target?.processIdentifier, Date().timeIntervalSince(last.date) < 120 {
            return last.text
        }
        return nil
    }

    private func insert(_ text: String, target: NSRunningApplication?, releasedAt: Date, isMacro: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        let appName = target?.localizedName
        if settings.injection.bloquerSiAppChangee, let t = target, front?.processIdentifier != t.processIdentifier {
            history.add(.init(text: text, appName: appName, inserted: false))
            hud.show(.warning, "Application changée : texte gardé dans l'historique (menu)", autoHide: 3)
            return
        }

        let startLocation = isMacro ? AccessibilityBridge.cursorLocation() : nil
        injector.paste(text, restoreAfterMs: settings.injection.delaiRestaurationMs)
        history.add(.init(text: text, appName: appName, inserted: true))
        lastInjection = (front?.processIdentifier ?? 0, text, Date())

        let ms = Date().timeIntervalSince(releasedAt) * 1000
        hud.show(.done, String(format: "%.0f ms", ms), autoHide: 0.9)

        if isMacro && settings.injection.selectionnerPremierChamp {
            let length = (text as NSString).length
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
                let limit = startLocation.map { NSRange(location: $0, length: length) }
                AccessibilityBridge.selectField(forward: true, limitTo: limit)
            }
        }
    }


    // MARK: - Dictée au fil de l'eau

    /// Choix du menu (nil = config.json).
    var streamingOverride: Bool? {
        get { UserDefaults.standard.object(forKey: "dictee.continue") as? Bool }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: "dictee.continue") }
            else { UserDefaults.standard.removeObject(forKey: "dictee.continue") }
        }
    }

    var streamingActive: Bool { streamingOverride ?? settings.dicteeContinue.actif }

    func setStreaming(_ on: Bool) {
        streamingOverride = on
        hud.show(.info, on ? "Dictée au fil de l'eau : le texte s'insère à chaque pause"
                           : "Dictée classique : le texte s'insère à la fin", autoHide: 2.5)
    }

    /// L'utilisateur dicte la ponctuation (« virgule », « point »…) : appris
    /// dès qu'une commande de ponctuation est entendue, pour retirer aussi
    /// la ponctuation devinée par Whisper dans les morceaux qui n'en ont pas.
    private var dictatesPunctuation: Bool {
        get { UserDefaults.standard.bool(forKey: "dictee.ponctuationDictee") }
        set { UserDefaults.standard.set(newValue, forKey: "dictee.ponctuationDictee") }
    }

    @MainActor
    final class StreamSession {
        let target: NSRunningApplication?
        let segmenter: SpeechSegmenter
        let pipeline: TextPipeline
        var eff: EffectiveSettings
        /// Échantillons déjà découpés (index dans liveAudio)
        var cursor = 0
        /// Texte avant le curseur au début, puis texte inséré
        var context: String?
        /// Texte de cette dictée
        var text = ""
        /// Transcription en cours (une seule à la fois, dans l'ordre)
        var busy = false
        /// Longueur de l'audio lors du dernier aperçu
        var previewedAt = 0
        var blocked = false
        var timer: Timer?
        var lastSegmentAt = Date()
        /// Morceaux insérés (position dans l'audio, textes) : dictée gardée
        var segments: [ArchivedDictation.Segment] = []

        init(target: NSRunningApplication?, segmenter: SpeechSegmenter, pipeline: TextPipeline, eff: EffectiveSettings) {
            self.target = target
            self.segmenter = segmenter
            self.pipeline = pipeline
            self.eff = eff
        }
    }

    private var stream: StreamSession?

    private func startStream() {
        let c = settings.dicteeContinue
        var eff = settings.effective(for: targetApp?.bundleIdentifier)
        if eff.post.ponctuationWhisper == "auto" && dictatesPunctuation { eff.post.ponctuationWhisper = "supprimer" }
        let st = StreamSession(
            target: targetApp,
            segmenter: SpeechSegmenter(pauseMs: max(200, c.pauseMs), maxSeconds: max(5, c.dureeMaxS),
                                       minLevel: Float(settings.stt.seuilSilence)),
            pipeline: TextPipeline(lexicon: config.lexicon), eff: eff)
        st.context = cursorContext(target: targetApp)
        stream = st
        st.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.streamTick() }
        }
    }

    /// Toutes les 250 ms : une pause ? → transcrire et insérer la phrase.
    /// Sinon, aperçu des mots en cours dans l'indicateur.
    private func streamTick() {
        guard let st = stream, state == .recording, !st.busy else { return }
        let audio = recorder.liveAudio(from: st.cursor)
        if let cut = st.segmenter.nextCut(audio) {
            let segment = Array(audio[..<cut])
            let start = st.cursor
            st.cursor += cut
            st.previewedAt = 0
            st.busy = true
            Task {
                await streamSegment(segment, start: start, st)
                st.busy = false
            }
        } else if settings.dicteeContinue.apercu, audio.count - st.previewedAt >= 12_000,
                  audio.count <= 12 * 16_000,
                  st.segmenter.hasSpeech(audio) {
            st.previewedAt = audio.count
            st.busy = true
            Task {
                await streamPreview(audio, st)
                st.busy = false
            }
        }
    }

    private func streamPrompt(_ st: StreamSession) -> String? {
        let limit = speed.promptMax
        guard limit > 0 else { return nil }
        return SpeechSegmenter.prompt(vocabulary: whisperPrompt, previous: st.text, maxPrevious: min(200, limit))
    }

    private func streamPreview(_ audio: [Float], _ st: StreamSession) async {
        guard let raw = try? await transcriber.transcribe(
            recorder.cleanSegment(audio), language: settings.stt.langue, prompt: streamPrompt(st)) else { return }
        guard stream === st, state == .recording else { return }
        let words = TextPipeline.removeHallucinations(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        hud.show(.listening, "… " + String(words.suffix(90)))
    }

    /// Transcrit un morceau et l'insère à la suite.
    private func streamSegment(_ segment: [Float], start: Int, _ st: StreamSession) async {
        guard segment.count >= 4_800, st.segmenter.hasSpeech(segment) else { return }
        let raw: String
        do {
            raw = try await transcriber.transcribe(
                recorder.cleanSegment(segment), language: settings.stt.langue, prompt: streamPrompt(st))
        } catch {
            hud.show(.warning, error.localizedDescription, autoHide: 3)
            return
        }
        guard stream === st else { return }   // dictée annulée entre-temps
        if settings.general.journaliserTexte { Log.app.info("Brut (morceau) : \(raw, privacy: .private)") }

        // Modèle (macro) dicté seul pendant la dictée
        if let match = config.macros.match(raw) {
            switch match {
            case .macro(let m):
                streamInsert(m.body, st, isMacro: true)
            case .notFound(let q):
                hud.show(.warning, "Modèle introuvable : « \(q) »", autoHide: 3)
            }
            return
        }

        if st.eff.post.ponctuationWhisper == "auto",
           VoiceCommands.hasPunctuationCommand(raw, pointAlone: st.eff.post.pointSeul) {
            // Dès la 1re commande de ponctuation : la ponctuation est dictée
            dictatesPunctuation = true
            st.eff.post.ponctuationWhisper = "supprimer"
        }
        var text = st.pipeline.process(raw, settings: st.eff)
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        text = st.pipeline.adaptToCursor(text, before: st.context, settings: st.eff)
        streamInsert(text, st, isMacro: false)
        st.segments.append(.init(debut: start, fin: start + segment.count, brut: raw, texte: text))
    }

    private func streamInsert(_ text: String, _ st: StreamSession, isMacro: Bool) {
        st.text += text
        st.lastSegmentAt = Date()
        if st.blocked { return }
        if settings.injection.bloquerSiAppChangee, let t = st.target,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != t.processIdentifier {
            st.blocked = true
            hud.show(.warning, "Application changée : la suite est gardée dans l'historique", autoHide: 3)
            return
        }
        let startLocation = isMacro ? AccessibilityBridge.cursorLocation() : nil
        injector.paste(text, restoreAfterMs: settings.injection.delaiRestaurationMs)
        st.context = (st.context ?? "") + text
        lastInjection = (st.target?.processIdentifier ?? 0, st.context ?? text, Date())
        if state == .recording {
            hud.show(.listening, "✓ " + String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(90)))
        }
        if isMacro && settings.injection.selectionnerPremierChamp {
            let length = (text as NSString).length
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(150)) {
                let limit = startLocation.map { NSRange(location: $0, length: length) }
                AccessibilityBridge.selectField(forward: true, limitTo: limit)
            }
        }
    }

    /// Fin de la dictée : transcrit la dernière phrase, puis termine.
    private func stopStream() {
        guard let st = stream else { return }
        st.timer?.invalidate()
        _ = recorder.end()
        let rawCapture = keepDictations ? recorder.lastRaw : []
        hud.stopLevel()
        if settings.general.sons { NSSound(named: "Pop")?.play() }
        let releasedAt = Date()
        if recorder.lastStats.isSilent {
            stream = nil
            state = .ready
            hud.show(.warning, "Aucun son reçu de « \(recorder.lastStats.device) » : menu ▸ Micro ▸ Tester le micro…", autoHide: 5)
            return
        }
        let all = recorder.lastStream
        let tail = st.cursor < all.count ? Array(all[st.cursor...]) : []
        let tailStart = st.cursor
        state = .processing
        hud.show(.transcribing, st.text.isEmpty ? "Transcription…" : "Dernière phrase…")
        Task {
            // Attendre le morceau (ou l'aperçu) en cours : l'ordre est conservé
            while st.busy { try? await Task.sleep(nanoseconds: 20_000_000) }
            await streamSegment(tail, start: tailStart, st)
            stream = nil
            state = .ready
            if !rawCapture.isEmpty {
                archiveDictation(rawCapture, segments: st.segments.filter { $0.fin <= rawCapture.count },
                                 app: st.target?.localizedName)
            }
            if st.text.isEmpty {
                hud.show(.info, "Rien entendu", autoHide: 1.2)
                return
            }
            history.add(.init(text: st.text, appName: st.target?.localizedName, inserted: !st.blocked))
            if !st.blocked {
                let ms = Date().timeIntervalSince(releasedAt) * 1000
                hud.show(.done, String(format: "%.0f ms", ms), autoHide: 0.9)
            }
        }
    }

    // MARK: - Vitesse

    /// Réglage optimisé choisi dans l'atelier (nil = config.json).
    var speedOverride: AppSettings.SpeedChoice? {
        get {
            UserDefaults.standard.data(forKey: "vitesse.reglage")
                .flatMap { try? JSONDecoder().decode(AppSettings.SpeedChoice.self, from: $0) }
        }
        set {
            if let v = newValue, let d = try? JSONEncoder().encode(v) { UserDefaults.standard.set(d, forKey: "vitesse.reglage") }
            else { UserDefaults.standard.removeObject(forKey: "vitesse.reglage") }
        }
    }

    var speed: AppSettings.SpeedChoice { settings.stt.speed(override: speedOverride) }

    private var currentCompute: Transcriber.Compute {
        Transcriber.Compute(encoder: speed.encodeur, decoder: speed.decodeur)
    }

    /// Vocabulaire donné à Whisper avant chaque dictée.
    var whisperPrompt: String? { prompt(maxCharacters: speed.promptMax) }

    func prompt(maxCharacters: Int) -> String? {
        maxCharacters > 0 ? config.lexicon.whisperPrompt(maxCharacters: maxCharacters) : nil
    }

    /// Applique un réglage de vitesse (nil = revenir à config.json).
    func applySpeed(_ choice: AppSettings.SpeedChoice?) {
        let before = currentCompute
        speedOverride = choice
        if currentCompute != before { loadModel() }
        hud.show(.info, "Vitesse : \(speed.label)", autoHide: 3)
    }

    /// Optimiseur : recharge le modèle avec d'autres composants de calcul
    /// (le moteur doit être réservé par beginExclusive).
    func loadComputeForBenchmark(_ c: Transcriber.Compute) async throws {
        try await transcriber.load(model: activeModel, offline: settings.stt.horsLigne, compute: c)
    }

    /// Optimiseur : revient aux composants du réglage en vigueur.
    func restoreComputeAfterBenchmark() async {
        try? await transcriber.load(model: activeModel, offline: settings.stt.horsLigne, compute: currentCompute)
    }

    /// Optimiseur : transcription niveau 1 avec un vocabulaire donné.
    func transcribeForBenchmark(_ audio: [Float], promptMax: Int) async throws -> String {
        let raw = try await transcriber.transcribe(audio, language: settings.stt.langue, prompt: prompt(maxCharacters: promptMax))
        return TextPipeline(lexicon: config.lexicon).process(raw, settings: settings.effective(for: nil))
    }

    // MARK: - Micro

    /// Micro choisi dans le menu (nil = config.json ; "" = micro par défaut du système).
    var microphoneOverride: String? {
        get { UserDefaults.standard.string(forKey: "audio.micro") }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: "audio.micro") }
            else { UserDefaults.standard.removeObject(forKey: "audio.micro") }
        }
    }

    private var microphoneSetting: String { microphoneOverride ?? settings.audio.peripherique }

    /// Nom du micro utilisé (nil = micro par défaut du système).
    var microphoneName: String? { recorder.deviceName }

    var availableMicrophones: [String] { AudioRecorder.inputDevices().map(\.1) }

    func selectMicrophone(_ name: String) {
        guard state != .recording, state != .processing else {
            hud.show(.warning, "Terminez la dictée avant de changer de micro", autoHide: 2)
            return
        }
        microphoneOverride = name
        recorder.configure(deviceSubstring: name, alwaysOn: settings.audio.toujoursOuvert,
                           prerollMs: settings.audio.prerollMs)
        hud.show(.info, "Micro : \(recorder.deviceName ?? "micro par défaut du système")", autoHide: 2)
    }

    // MARK: - Test du micro

    struct MicTest {
        let stats: AudioRecorder.Stats
        let raw: [Float]
        let cleaned: [Float]
    }

    /// Enregistre `seconds` secondes et renvoie le diagnostic (nil si occupé).
    func testMicrophone(seconds: Double = 3) async -> Result<MicTest, Error>? {
        guard state != .recording, state != .processing else { return nil }
        do { try recorder.begin() } catch { return .failure(error) }
        hud.show(.listening, "Test du micro : parlez…")
        hud.startLevel { [recorder] in recorder.level }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        let cleaned = recorder.end()
        hud.stopLevel()
        hud.hide()
        return .success(MicTest(stats: recorder.lastStats, raw: recorder.lastRaw, cleaned: cleaned))
    }

    // MARK: - Réduction du bruit

    /// Choix du menu (nil = config.json).
    private var noiseOverride: String? {
        get { UserDefaults.standard.string(forKey: "audio.bruit") }
        set { UserDefaults.standard.set(newValue, forKey: "audio.bruit") }
    }

    var noiseReduction: AudioCleanup.Strength { recorder.cleanup.noiseReduction }

    func selectNoiseReduction(_ s: AudioCleanup.Strength) {
        noiseOverride = s.rawValue
        recorder.cleanup = settings.audio.cleanupOptions(strength: s.rawValue)
        hud.show(.info, "Réduction du bruit : \(s.label)", autoHide: 2)
    }

    // MARK: - IA externe

    /// Correction de chaque dictée choisie dans le menu (nil = config.json / profil).
    var cloudOverride: Bool? {
        get { UserDefaults.standard.object(forKey: "ia.dictee") as? Bool }
        set {
            if let v = newValue { UserDefaults.standard.set(v, forKey: "ia.dictee") }
            else { UserDefaults.standard.removeObject(forKey: "ia.dictee") }
        }
    }

    var cloudDictationActive: Bool {
        settings.iaExterne.actif && (cloudOverride ?? settings.iaExterne.correctionDictee)
    }

    /// Corrige et met en forme le texte sélectionné dans l'application au
    /// premier plan, puis le remplace.
    /// Texte sélectionné dans l'application au premier plan (accessibilité,
    /// sinon copie Cmd+C en préservant le presse-papiers).
    func selectedTextInFrontApp() async -> String? {
        try? await Task.sleep(nanoseconds: 150_000_000)
        var selected = AccessibilityBridge.selectedText() ?? ""
        if selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            selected = await injector.copySelection() ?? ""
        }
        return selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : selected
    }

    func correctSelection() {
        guard state == .ready else { return }
        guard settings.iaExterne.actif else {
            hud.show(.warning, "IA externe désactivée dans config.json", autoHide: 3)
            return
        }
        let target = NSWorkspace.shared.frontmostApplication
        state = .processing
        Task {
            defer { state = .ready }
            // Laisse relâcher les touches du raccourci avant un éventuel Cmd+C
            try? await Task.sleep(nanoseconds: 150_000_000)
            var selected = AccessibilityBridge.selectedText() ?? ""
            if selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                selected = await injector.copySelection() ?? ""
            }
            guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                hud.show(.info, "Sélectionnez d'abord le texte à corriger", autoHide: 2)
                return
            }
            hud.show(.refining, "Correction de la sélection par l'IA externe…")
            do {
                let eff = settings.effective(for: target?.bundleIdentifier)
                let client = try CloudAIClient(settings: settings.iaExterne)
                let ctx = ConfigStore.cloudContext(settings: settings.iaExterne, lexicon: config.lexicon, for: selected)
                let out = try await client.correct(selected, style: eff.style, guarded: settings.iaExterne.gardeFous, context: ctx)
                guard out.accepted else {
                    hud.show(.warning, "Correction ignorée : \(out.reason ?? "?")", autoHide: 3)
                    return
                }
                let text = TextPipeline(lexicon: config.lexicon).finalize(out.text, settings: eff)
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target?.processIdentifier else {
                    history.add(.init(text: text, appName: target?.localizedName, inserted: false))
                    hud.show(.warning, "Application changée : correction gardée dans l'historique", autoHide: 3)
                    return
                }
                injector.paste(text, restoreAfterMs: settings.injection.delaiRestaurationMs)
                history.add(.init(text: text, appName: target?.localizedName, inserted: true))
                hud.show(.done, String(format: "Sélection corrigée (%.1f s)", out.seconds), autoHide: 1.5)
            } catch {
                hud.show(.warning, "IA externe : \(error.localizedDescription)", autoHide: 4)
            }
        }
    }

    func repasteLast() {
        guard let last = history.last else {
            hud.show(.info, "Historique vide", autoHide: 1.2)
            return
        }
        injector.paste(last.text, restoreAfterMs: settings.injection.delaiRestaurationMs)
    }

    func copyToClipboard(_ text: String) {
        injector.copy(text)
        hud.show(.done, "Copié dans le presse-papiers", autoHide: 1.2)
    }

    func insertMacro(_ m: MacroLibrary.Macro) {
        // Depuis le menu : l'app cible est celle qui était active avant l'ouverture du menu
        insert(m.body, target: nil, releasedAt: Date(), isMacro: true)
    }

    func clearHistory() { history.clear() }

    // MARK: - Apprentissage HID

    func startHIDLearning() {
        learningHID = true
        hid.onLearn = { [weak self] key, pressed in
            if pressed { self?.hud.show(.info, "Bouton \(key)", autoHide: 4) }
        }
        let h = hidSettings
        if !hid.start(vendorID: h.vendorId, productID: h.productId, exclusive: false, buttons: [:]) {
            Permissions.requestInputMonitoring()
        }
        hud.show(.info, "Appuyez sur les boutons du micro (vendor_id \(h.vendorId))…", autoHide: 6)
    }

    func stopHIDLearning() {
        learningHID = false
        hid.onLearn = nil
        startHID()
    }

    var isLearningHID: Bool { learningHID }

    // MARK: - Atelier d'entraînement

    enum WorkshopKey { case down, up, toggle, cancel }
    /// Défini par l'atelier : reçoit la touche de dictée quand RadWhisper est au premier plan.
    var workshopHotkey: ((WorkshopKey) -> Void)?

    struct WorkshopTake {
        let audio: [Float]
        /// Audio brut (avant réduction du bruit) : c'est lui qui est conservé
        let rawAudio: [Float]
        let raw: String
        let processed: String
        let seconds: Double
    }

    var inputLevel: Float { recorder.level }

    /// Démarre un enregistrement pour l'atelier. Renvoie un message d'erreur, ou nil.
    func workshopBegin() -> String? {
        switch state {
        case .ready: break
        case .loading: return "Le modèle est en cours de chargement…"
        case .failed(let m): return m
        case .recording, .processing: return "Une dictée est déjà en cours."
        }
        do { try recorder.begin() } catch { return error.localizedDescription }
        state = .recording
        if settings.general.sons { NSSound(named: "Tink")?.play() }
        return nil
    }

    func workshopCancel() {
        guard state == .recording else { return }
        recorder.cancel()
        state = .ready
    }

    /// Arrête l'enregistrement, transcrit (niveau 1, sans LLM ni contexte).
    func workshopEnd() async throws -> WorkshopTake? {
        guard state == .recording else { return nil }
        let audio = recorder.end()
        if settings.general.sons { NSSound(named: "Pop")?.play() }
        let seconds = Double(audio.count) / 16_000
        guard seconds >= 0.3, Self.rms(audio) >= Float(settings.stt.seuilSilence) else {
            state = .ready
            return nil
        }
        state = .processing
        defer { state = .ready }
        let prompt = whisperPrompt
        let raw = try await transcriber.transcribe(audio, language: settings.stt.langue, prompt: prompt)
        let processed = TextPipeline(lexicon: config.lexicon).process(raw, settings: settings.effective(for: nil))
        return WorkshopTake(audio: audio, rawAudio: recorder.lastRaw, raw: raw, processed: processed, seconds: seconds)
    }

    // MARK: - Comparatif des réductions de bruit

    /// Réserve le moteur (pas de dictée pendant le comparatif). Faux si occupé.
    func beginExclusive() -> Bool {
        guard state == .ready else { return false }
        state = .processing
        return true
    }

    func endExclusive() {
        if state == .processing { state = .ready }
    }

    /// Transcription d'un audio déjà nettoyé, niveau 1 comme dans l'atelier.
    func transcribeForComparison(_ audio: [Float]) async throws -> String {
        let prompt = whisperPrompt
        let raw = try await transcriber.transcribe(audio, language: settings.stt.langue, prompt: prompt)
        return TextPipeline(lexicon: config.lexicon).process(raw, settings: settings.effective(for: nil))
    }

    var audioSettings: AppSettings.Audio { settings.audio }

    /// Ajoute un remplacement au lexique et recharge la configuration.
    func addLexiconReplacement(from: String, to: String) throws {
        try ConfigStore.addReplacement(from: from, to: to)
        config = ConfigStore.load()
    }
}
