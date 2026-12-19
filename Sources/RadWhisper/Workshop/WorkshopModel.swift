import AppKit
import AVFoundation
import RadWhisperCore
import RadWhisperEngine
import UniformTypeIdentifiers

/// État de l'atelier d'entraînement (corpus, lecture guidée, dictée corrigée).
@MainActor
final class WorkshopModel: ObservableObject {
    enum Tab: Hashable { case corpus, reading, dictation, data, training }
    enum Phase: Equatable { case idle, recording, transcribing, review }

    let controller: DictationController
    let store: TrainingStore
    let training = TrainingRunner()

    @Published var tab: Tab = .corpus
    @Published var corpus: [CorpusReport] = []
    @Published var samples: [TrainingSample] = []
    @Published var selectedReportID: UUID?
    @Published var phase: Phase = .idle
    @Published var level: Float = 0
    @Published var message: String?

    /// Vrai : vous prononcez la ponctuation (« virgule », « à la ligne »…)
    @Published var dictatePunctuation: Bool {
        didSet { UserDefaults.standard.set(dictatePunctuation, forKey: "atelier.dictePonctuation") }
    }

    // Lecture guidée
    @Published var readingReportID: UUID?  // nil = tous les comptes rendus
    /// Lecture ciblée : passages contenant les mots ratés sur le banc d'essai
    @Published var targetedReading = false {
        didSet { readingIndex = 0 }
    }
    @Published private(set) var weakWords: TargetedReading.WeakWords?
    /// Exemples de synthèse (voix du Mac) ajoutés à l'entraînement
    @Published var useSynthetic: Bool {
        didSet { UserDefaults.standard.set(useSynthetic, forKey: "atelier.synthese") }
    }
    @Published var readingIndex = 0
    @Published var heardText = ""
    @Published var heardWER: Double?
    private var lastTake: DictationController.WorkshopTake?

    // Comptes rendus corrigés dans un autre logiciel (WorkshopImport.swift)
    @Published var archivedDictations: [ArchivedDictation] = []
    @Published var importRunning = false
    @Published var importStatus = ""
    @Published var importProposals: [ImportProposal] = []
    var importTexts: [String] = []
    @Published var importAddToCorpus = true
    @Published var keepDictations: Bool {
        didSet { controller.keepDictations = keepDictations; refreshArchive() }
    }
    @Published var keepDictationDays: Int {
        didSet { controller.keepDictationDays = keepDictationDays }
    }

    // Dictée corrigée
    @Published var editedText = ""
    @Published var proposedText = ""
    @Published var suggestions: [TextMetrics.Correction] = []

    private var levelTimer: Timer?
    private var player: AVAudioPlayer?

    init(controller: DictationController) {
        self.controller = controller
        store = TrainingStore(root: ConfigStore.trainingDirectory)
        dictatePunctuation = UserDefaults.standard.object(forKey: "atelier.dictePonctuation") as? Bool ?? true
        useSynthetic = UserDefaults.standard.object(forKey: "atelier.synthese") as? Bool ?? true
        keepDictations = controller.keepDictations
        keepDictationDays = controller.keepDictationDays
        reload()
    }

    func reload() {
        corpus = store.loadCorpus().sorted { $0.dateAjout > $1.dateAjout }
        samples = store.samples()
        benchResults = store.loadBenchResults()
        weakWords = store.loadWeakWords()
        archivedDictations = store.archivedDictations()
        if selectedReportID == nil { selectedReportID = corpus.first?.id }
    }

    var stats: TrainingStore.Stats { TrainingStore.stats(samples) }

    // MARK: - Corpus

    private var homophoneRefresh: Task<Void, Never>?

    /// Le correcteur d'homophones apprend sur le corpus et les exemples
    /// validés : mis à jour 2 s après la dernière modification.
    private func scheduleHomophoneRefresh() {
        homophoneRefresh?.cancel()
        homophoneRefresh = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.controller.refreshHomophones()
        }
    }

    func newReport() {
        let r = CorpusReport(titre: "Nouveau compte rendu", type: "Autre", texte: "")
        corpus.insert(r, at: 0)
        selectedReportID = r.id
        saveCorpus()
    }

    func updateReport(_ r: CorpusReport) {
        guard let i = corpus.firstIndex(where: { $0.id == r.id }) else { return }
        corpus[i] = r
        saveCorpus()
    }

    func deleteReport(_ id: UUID) {
        corpus.removeAll { $0.id == id }
        if selectedReportID == id { selectedReportID = corpus.first?.id }
        saveCorpus()
    }

    func saveCorpus() {
        do { try store.saveCorpus(corpus) } catch { message = "Enregistrement impossible : \(error.localizedDescription)" }
        scheduleHomophoneRefresh()
    }

    /// Import de fichiers texte, Word (.docx/.doc), RTF, ODT.
    func importFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText, .rtf, .rtfd, .text]
            + ["docx", "doc", "odt", "md"].compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choisissez des comptes rendus (anonymisés)"
        guard panel.runModal() == .OK else { return }
        var added = 0
        for url in panel.urls {
            guard let text = Self.readDocument(url), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let title = url.deletingPathExtension().lastPathComponent
            corpus.insert(CorpusReport(titre: title, type: CorpusReport.guessType(title: title, text: text), texte: text), at: 0)
            added += 1
        }
        saveCorpus()
        selectedReportID = corpus.first?.id
        message = "\(added) compte(s) rendu(s) importé(s)"
    }

    static func readDocument(_ url: URL) -> String? {
        if ["txt", "md", "text"].contains(url.pathExtension.lowercased()) {
            // UTF-8, sinon Latin-1 (fichiers texte Windows)
            return (try? String(contentsOf: url, encoding: .utf8))
                ?? (try? String(contentsOf: url, encoding: .isoLatin1))
        }
        guard let attr = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else { return nil }
        return attr.string
    }

    // MARK: - Lecture guidée

    struct Passage: Equatable {
        let reportID: UUID
        let reportTitle: String
        let index: Int
        let count: Int
        let text: String
        /// Lecture ciblée : mots difficiles présents dans le passage
        var targets: [String] = []
    }

    /// Passages non encore lus du (ou des) compte(s) rendu(s) choisi(s).
    /// En lecture ciblée : seulement ceux qui contiennent des mots ratés sur
    /// le banc d'essai, les plus utiles d'abord.
    var pendingPassages: [Passage] {
        let done = Set(samples.compactMap { s in s.rapportId.map { "\($0.uuidString)#\(s.segment ?? -1)" } })
        let reports = readingReportID.map { id in corpus.filter { $0.id == id } } ?? corpus
        var out: [Passage] = []
        for r in reports {
            let segs = ReadingSegmenter.segments(r.texte)
            for (i, s) in segs.enumerated() where !done.contains("\(r.id.uuidString)#\(i)") {
                out.append(Passage(reportID: r.id, reportTitle: r.titre, index: i, count: segs.count, text: s))
            }
        }
        guard targetedReading else { return out }
        let ranked = TargetedReading.rank(out.map(\.text), weak: weakWords?.mots ?? [:])
        return ranked.map { c in
            var p = out[c.index]
            p.targets = c.words
            return p
        }
    }

    /// Mots difficiles qu'aucun passage restant ne contient (à ajouter au corpus).
    var weakWordsWithoutPassage: [String] {
        guard let w = weakWords else { return [] }
        let covered = Set(pendingPassages.flatMap(\.targets))
        return w.ranked.map { $0.0 }.filter { !covered.contains($0) }
    }

    var currentPassage: Passage? {
        let p = pendingPassages
        guard !p.isEmpty else { return nil }
        return p[min(readingIndex, p.count - 1)]
    }

    func skipPassage() {
        readingIndex = (readingIndex + 1) % max(1, pendingPassages.count)
        resetTake()
    }

    func validateReading() {
        guard let take = lastTake, let p = currentPassage else { return }
        let sample = TrainingSample(
            source: "lecture", rapportId: p.reportID, segment: p.index,
            texteEcrit: p.text, texteCible: SpokenForm.make(p.text, dictatePunctuation: dictatePunctuation),
            texteEntendu: take.raw, duree: take.seconds, wer: heardWER)
        save(sample, audio: take.rawAudio.isEmpty ? take.audio : take.rawAudio)
        resetTake()
    }

    // MARK: - Dictée corrigée

    func validateDictation() {
        guard let take = lastTake else { return }
        let final = editedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { return }
        let sample = TrainingSample(
            source: "dictee", texteEcrit: final,
            texteCible: SpokenForm.make(final, dictatePunctuation: dictatePunctuation),
            texteEntendu: take.raw, duree: take.seconds,
            wer: TextMetrics.wordErrorRate(reference: final, hypothesis: proposedText))
        save(sample, audio: take.rawAudio.isEmpty ? take.audio : take.rawAudio)
        suggestions = TextMetrics.corrections(original: proposedText, corrected: final)
        message = suggestions.isEmpty ? "Exemple enregistré" : "Exemple enregistré — corrections détectées ci-dessous"
        lastTake = nil
        phase = .idle
    }

    func addSuggestionToLexicon(_ c: TextMetrics.Correction) {
        do {
            try controller.addLexiconReplacement(from: c.from, to: c.to)
            suggestions.removeAll { $0 == c }
            message = "Ajouté au lexique : « \(c.from) » → « \(c.to) » (effet immédiat)"
        } catch {
            message = "Lexique : \(error.localizedDescription)"
        }
    }

    // MARK: - Enregistrement (commun)

    func toggleRecording() {
        phase == .recording ? stopRecording() : startRecording()
    }

    func startRecording() {
        guard phase != .recording, phase != .transcribing else { return }
        stopPlayback()
        if let err = controller.workshopBegin() {
            message = err
            return
        }
        message = nil
        suggestions = []
        phase = .recording
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.level = self?.controller.inputLevel ?? 0 }
        }
    }

    func cancelRecording() {
        levelTimer?.invalidate()
        level = 0
        controller.workshopCancel()
        phase = lastTake == nil ? .idle : .review
    }

    func stopRecording() {
        guard phase == .recording else { return }
        levelTimer?.invalidate()
        level = 0
        phase = .transcribing
        Task {
            do {
                guard let take = try await controller.workshopEnd() else {
                    message = "Enregistrement trop court ou silencieux"
                    phase = lastTake == nil ? .idle : .review
                    return
                }
                lastTake = take
                switch tab {
                case .reading:
                    heardText = take.processed
                    heardWER = currentPassage.map { TextMetrics.wordErrorRate(reference: $0.text, hypothesis: take.processed) }
                case .dictation:
                    proposedText = take.processed
                    editedText = take.processed
                default: break
                }
                phase = .review
            } catch {
                message = error.localizedDescription
                phase = .idle
            }
        }
    }

    func resetTake() {
        lastTake = nil
        heardText = ""
        heardWER = nil
        phase = .idle
    }

    func playLastTake() {
        guard let take = lastTake else { return }
        play(data: WAVFile.encode(take.audio))
    }

    func save(_ sample: TrainingSample, audio: [Float]) {
        do {
            try store.addSample(sample, audio: audio)
            samples.insert(sample, at: 0)
            scheduleHomophoneRefresh()
        } catch {
            message = "Enregistrement impossible : \(error.localizedDescription)"
        }
    }

    /// Touche de dictée (Option droite / bouton du micro) quand l'atelier est au premier plan.
    func handleKey(_ k: DictationController.WorkshopKey) {
        guard tab == .reading || tab == .dictation else { return }
        switch k {
        case .down: startRecording()
        case .up: stopRecording()
        case .toggle: toggleRecording()
        case .cancel: if phase == .recording { cancelRecording() }
        }
    }

    // MARK: - Données

    func play(_ sample: TrainingSample) {
        stopPlayback()
        player = try? AVAudioPlayer(contentsOf: store.audioURL(sample.id))
        player?.play()
    }

    func play(data: Data) {
        stopPlayback()
        player = try? AVAudioPlayer(data: data)
        player?.play()
    }

    func stopPlayback() {
        player?.stop()
        player = nil
    }

    func delete(_ sample: TrainingSample) {
        store.delete(sample.id)
        samples.removeAll { $0.id == sample.id }
    }

    func deleteAll() {
        let alert = NSAlert()
        alert.messageText = "Supprimer tous les enregistrements ?"
        alert.informativeText = "Les \(samples.count) exemples (audio et textes) seront effacés. Les comptes rendus sont conservés."
        alert.addButton(withTitle: "Supprimer")
        alert.addButton(withTitle: "Annuler")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.deleteAllSamples()
        samples = []
    }

    func openFolder() {
        NSWorkspace.shared.open(store.root)
    }

    // MARK: - IA externe (génération et amélioration de comptes rendus)

    @Published var aiBusy = false
    /// Texte d'origine des comptes rendus améliorés (pour revenir en arrière)
    @Published private(set) var originals: [UUID: String] = [:]

    /// Consignes, vocabulaire et modèles de style (le compte rendu traité est exclu des modèles).
    private func cloudContext(for text: String) -> CloudPrompts.Context {
        let ia = controller.settings.iaExterne
        var ctx = ConfigStore.cloudContext(settings: ia, lexicon: controller.config.lexicon, for: text)
        let others = corpus.filter { $0.texte != text }
        ctx.examples = CloudPrompts.selectExamples(from: others, for: text, count: ia.exemplesStyle)
        return ctx
    }

    var styleModelCount: Int { corpus.filter { $0.modeleStyle == true }.count }

    func setStyleModel(_ id: UUID, _ on: Bool) {
        guard var r = corpus.first(where: { $0.id == id }) else { return }
        r.modeleStyle = on ? true : nil
        updateReport(r)
    }

    private func cloudClient() -> CloudAIClient? {
        do {
            return try CloudAIClient(settings: controller.settings.iaExterne)
        } catch {
            message = error.localizedDescription
            let alert = NSAlert()
            alert.messageText = "IA externe indisponible"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return nil
        }
    }

    func generateReports() {
        let alert = NSAlert()
        alert.messageText = "Générer des comptes rendus fictifs"
        alert.informativeText = "Rédigés par l'IA externe pour la lecture guidée. Seule cette consigne est envoyée."
        let types = CorpusReport.types.filter { $0 != "Autre" }
        let typePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        typePopup.addItems(withTitles: types)
        let subject = NSTextField(frame: .zero)
        subject.placeholderString = "Thème (facultatif) : embolie pulmonaire, appendicite, genou…"
        let countPopup = NSPopUpButton(frame: .zero, pullsDown: false)
        countPopup.addItems(withTitles: ["1", "2", "3", "4", "5"])
        countPopup.selectItem(at: 2)
        let row = NSStackView(views: [typePopup, NSTextField(labelWithString: "Nombre :"), countPopup])
        let stack = NSStackView(views: [row, subject])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.frame = NSRect(x: 0, y: 0, width: 420, height: 60)
        subject.widthAnchor.constraint(equalToConstant: 420).isActive = true
        alert.accessoryView = stack
        alert.addButton(withTitle: "Générer")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn, let client = cloudClient() else { return }

        let type = typePopup.titleOfSelectedItem ?? "Scanner"
        let count = Int(countPopup.titleOfSelectedItem ?? "3") ?? 3
        let theme = subject.stringValue
        aiBusy = true
        message = "Génération de \(count) compte(s) rendu(s)…"
        Task {
            defer { aiBusy = false }
            do {
                let ctx = self.cloudContext(for: type)
                let r = try await client.run(.generate(type: type, subject: theme, count: count), context: ctx)
                let reports = CloudPrompts.parseGenerated(r.text)
                guard !reports.isEmpty else { message = "Aucun compte rendu exploitable dans la réponse"; return }
                for g in reports.reversed() {
                    corpus.insert(CorpusReport(titre: g.title, type: type, texte: g.text), at: 0)
                }
                selectedReportID = corpus.first?.id
                saveCorpus()
                message = String(format: "%d compte(s) rendu(s) générés (%.0f s)", reports.count, r.seconds)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func improveReport(_ id: UUID) {
        guard let report = corpus.first(where: { $0.id == id }),
              !report.texte.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let client = cloudClient() else { return }
        let original = report.texte
        aiBusy = true
        message = "Amélioration et mise en page…"
        Task {
            defer { aiBusy = false }
            do {
                let ctx = self.cloudContext(for: original)
                let r = try await client.run(.improve, text: original, context: ctx)
                var improved = LLMGuard.cleanOutput(r.text).replacingOccurrences(of: "**", with: "")
                improved = Typography.fixSpacing(improved, highSpace: controller.settings.effective(for: nil).highSpace)
                guard var current = corpus.first(where: { $0.id == id }) else { return }
                originals[id] = original
                current.texte = improved
                updateReport(current)
                let check = LLMGuard.validateFacts(original: original, candidate: improved)
                message = check.accepted
                    ? String(format: "Compte rendu amélioré (%.0f s) — relisez-le avant de l'utiliser", r.seconds)
                    : "⚠︎ Vérifiez : \(check.reason ?? "") — « Revenir à l'original » est possible"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    func restoreOriginal(_ id: UUID) {
        guard let text = originals[id], var r = corpus.first(where: { $0.id == id }) else { return }
        r.texte = text
        originals[id] = nil
        updateReport(r)
        message = "Texte d'origine rétabli"
    }

    // MARK: - Entraînement

    // MARK: - Comparatif des réductions de bruit

    struct NoiseResult: Identifiable {
        let id: AudioCleanup.Strength
        let wer: Double
        let seconds: Double
    }

    @Published private(set) var noiseResults: [NoiseResult] = []
    @Published private(set) var noiseComparing = false
    @Published private(set) var noiseProgress: Double = 0
    @Published private(set) var noiseStatus = ""
    private var noiseTask: Task<Void, Never>?

    static let comparisonSampleLimit = 30

    var noiseModes: [AudioCleanup.Strength] {
        AudioCleanup.Strength.allCases.filter { $0 != .deepfilter || DeepFilter.isAvailable }
    }

    func compareNoiseReduction() {
        guard !noiseComparing else { return }
        let chosen = Array(samples.filter { !$0.texteEcrit.isEmpty }.prefix(Self.comparisonSampleLimit))
        guard chosen.count >= 3 else {
            message = "Enregistrez au moins 3 exemples (lecture guidée) avant de comparer."
            return
        }
        guard controller.beginExclusive() else {
            message = "Le moteur est occupé (dictée en cours ou modèle en chargement)."
            return
        }
        let modes = noiseModes
        let audioSettings = controller.audioSettings
        noiseComparing = true
        noiseResults = []
        noiseProgress = 0
        noiseStatus = "Préparation…"
        let store = self.store
        noiseTask = Task {
            defer {
                controller.endExclusive()
                noiseComparing = false
            }
            // Audio des exemples (brut)
            let audios: [(TrainingSample, [Float])] = chosen.compactMap { s in
                guard let d = try? Data(contentsOf: store.audioURL(s.id)), let a = WAVFile.decode(d) else { return nil }
                return (s, a)
            }
            let df: DeepFilter? = modes.contains(.deepfilter)
                ? await Task.detached(priority: .userInitiated) { DeepFilter() }.value : nil
            let total = Double(audios.count * modes.count)
            var done = 0.0
            for mode in modes {
                var errors = 0.0
                var elapsed = 0.0
                for (sample, audio) in audios {
                    if Task.isCancelled { return }
                    noiseStatus = "\(mode.label) : \(Int(done) % max(audios.count, 1) + 1)/\(audios.count)"
                    let t0 = Date()
                    let cleaned: [Float] = await Task.detached(priority: .userInitiated) {
                        var o = audioSettings.cleanupOptions(strength: mode.rawValue)
                        if mode == .deepfilter, let df {
                            o.noiseReduction = .aucun
                            return AudioCleanup.process(df.process(audio), options: o)
                        }
                        return AudioCleanup.process(audio, options: o)
                    }.value
                    elapsed += Date().timeIntervalSince(t0)
                    let text = (try? await controller.transcribeForComparison(cleaned)) ?? ""
                    errors += TextMetrics.wordErrorRate(reference: sample.texteEcrit, hypothesis: text)
                    done += 1
                    noiseProgress = done / total
                }
                noiseResults.append(NoiseResult(id: mode, wer: errors / Double(max(audios.count, 1)),
                                                seconds: elapsed / Double(max(audios.count, 1))))
            }
            noiseStatus = "\(audios.count) exemples comparés"
        }
    }

    func cancelNoiseComparison() { noiseTask?.cancel() }

    var bestNoiseMode: AudioCleanup.Strength? { noiseResults.min { $0.wer < $1.wer }?.id }

    var currentNoiseMode: AudioCleanup.Strength { controller.noiseReduction }

    func useNoiseMode(_ m: AudioCleanup.Strength) {
        controller.selectNoiseReduction(m)
        objectWillChange.send()
    }

    func startTraining() {
        let alert = NSAlert()
        alert.messageText = "Entraîner un modèle personnalisé ?"
        let bench = benchSamples.count
        alert.informativeText = """
            \(samples.count) exemples, \(Int(stats.seconds / 60)) min d'audio\(bench >= 5
                ? " (dont \(bench) réservés au banc d'essai pour la mesure)"
                : " — conseil : créez d'abord le banc d'essai (onglet Données) pour une mesure fiable"). \
            Durée : 20 min à 1 h (davantage la première fois, le temps d'installer les outils). \
            Le Mac reste utilisable ; branchez-le sur secteur.

            Le modèle apprend sur le même son qu'en dictée (réduction du bruit : \(controller.noiseReduction.label)).

            Vos enregistrements ne quittent pas ce Mac : seuls les logiciels Python et le modèle \
            Whisper public sont téléchargés.
            """
        alert.addButton(withTitle: "Entraîner")
        alert.addButton(withTitle: "Annuler")
        let synth = NSButton(checkboxWithTitle: "Ajouter des exemples de synthèse (vos comptes rendus lus par une voix du Mac : vocabulaire seulement)",
                             target: nil, action: nil)
        synth.state = useSynthetic ? .on : .off
        synth.isEnabled = !corpus.isEmpty
        alert.accessoryView = synth
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        useSynthetic = synth.state == .on
        // Même amorce qu'en dictée (vocabulaire du lexique, réglage de vitesse compris)
        let prompt = controller.whisperPrompt ?? ""
        try? prompt.write(to: store.promptURL, atomically: true, encoding: .utf8)
        Task {
            let dir = await prepareCleanedAudio(samples)
            if useSynthetic && !corpus.isEmpty { await prepareSynthetic() }
            training.start(cleanedAudio: dir, prompt: store.promptURL, synthetic: useSynthetic)
        }
    }

    // MARK: - Exemples de synthèse (décodeur seulement)

    /// Passages du corpus à faire lire par les voix du Mac : jamais ceux du
    /// banc d'essai (la mesure resterait faussée), ceux qui contiennent des
    /// mots difficiles d'abord, 400 au plus.
    func syntheticPassages() -> [SyntheticVoice.Passage] {
        let bench = benchSamples
        let benchTexts = Set(bench.map { $0.texteEcrit.normalizedForMatching })
        let benchKeys = Set(bench.compactMap { s in s.rapportId.map { "\($0.uuidString)#\(s.segment ?? -1)" } })
        var all: [SyntheticVoice.Passage] = []
        for r in corpus {
            for (i, t) in ReadingSegmenter.segments(r.texte).enumerated()
            where !benchKeys.contains("\(r.id.uuidString)#\(i)") && !benchTexts.contains(t.normalizedForMatching) {
                all.append(.init(written: t, rapportId: r.id, segment: i))
            }
        }
        let ranked = TargetedReading.rank(all.map(\.written), weak: weakWords?.mots ?? [:]).map(\.index)
        let first = Set(ranked)
        let order = ranked + all.indices.filter { !first.contains($0) }
        return order.prefix(400).map { all[$0] }
    }

    func prepareSynthetic() async {
        let passages = syntheticPassages()
        let store = self.store
        let punct = dictatePunctuation
        preparingAudio = true
        preparingProgress = 0
        defer { preparingAudio = false; message = nil }
        message = "Exemples de synthèse : recherche des voix françaises…"
        let n = await Task.detached(priority: .userInitiated) { () -> Int in
            let voices = SyntheticVoice.frenchVoices()
            return SyntheticVoice.prepare(passages, store: store, dictatePunctuation: punct, voices: voices) { k, total in
                Task { @MainActor [weak self] in
                    self?.message = "Exemples de synthèse : \(k)/\(total) passages lus par les voix du Mac"
                    self?.preparingProgress = total == 0 ? 1 : Double(k) / Double(total)
                }
            }
        }.value
        Log.app.info("Exemples de synthèse : \(n, privacy: .public)")
    }

    // MARK: - Audio nettoyé (même son qu'en dictée)

    @Published private(set) var preparingAudio = false
    @Published private(set) var preparingProgress: Double = 0

    var cleanupOptions: AudioCleanup.Options {
        controller.audioSettings.cleanupOptions(strength: controller.noiseReduction.rawValue)
    }

    /// Nom du dossier d'un réglage de nettoyage (« doux-ph-norm »…).
    static func cleanupKey(_ o: AudioCleanup.Options) -> String {
        "\(o.noiseReduction.rawValue)\(o.highPass ? "-ph" : "")\(o.normalize ? "-norm" : "")"
    }

    /// Nettoie (une seule fois, mis en cache) l'audio des exemples avec le
    /// réglage actuel de l'application. nil : aucun nettoyage à appliquer.
    func prepareCleanedAudio(_ list: [TrainingSample]) async -> URL? {
        var o = cleanupOptions
        if o.noiseReduction == .deepfilter && !DeepFilter.isAvailable { o.noiseReduction = .doux }
        guard o.noiseReduction != .aucun || o.highPass || o.normalize else { return nil }
        let dir = store.cleanedDirectory(Self.cleanupKey(o))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let todo = list.filter { !FileManager.default.fileExists(atPath: dir.appendingPathComponent("\($0.id.uuidString).wav").path) }
        guard !todo.isEmpty else { return dir }
        preparingAudio = true
        preparingProgress = 0
        defer { preparingAudio = false }
        let store = self.store
        let options = o
        let df: DeepFilter? = o.noiseReduction == .deepfilter
            ? await Task.detached(priority: .userInitiated) { DeepFilter() }.value : nil
        for (i, sample) in todo.enumerated() {
            message = "Préparation du son comme en dictée : \(i + 1)/\(todo.count)"
            await Task.detached(priority: .userInitiated) {
                guard let d = try? Data(contentsOf: store.audioURL(sample.id)), let raw = WAVFile.decode(d) else { return }
                let out = Self.clean(raw, options: options, deepFilter: df)
                try? WAVFile.encode(out).write(to: dir.appendingPathComponent("\(sample.id.uuidString).wav"), options: .atomic)
            }.value
            preparingProgress = Double(i + 1) / Double(todo.count)
        }
        message = nil
        return dir
    }

    nonisolated static func clean(_ raw: [Float], options: AudioCleanup.Options, deepFilter: DeepFilter?) -> [Float] {
        var o = options
        if o.noiseReduction == .deepfilter {
            if let df = deepFilter {
                o.noiseReduction = .aucun
                return AudioCleanup.process(df.process(raw), options: o)
            }
            o.noiseReduction = .doux
        }
        return AudioCleanup.process(raw, options: o)
    }

    // MARK: - Banc d'essai

    var benchSamples: [TrainingSample] { samples.filter(\.isBench) }

    @Published private(set) var benchResults: [BenchResult] = []
    @Published private(set) var benchRunning = false
    @Published private(set) var benchProgress: Double = 0
    @Published private(set) var benchStatus = ""
    private var benchTask: Task<Void, Never>?

    func loadBenchResults() { benchResults = store.loadBenchResults() }

    /// Réserve un quart des exemples (10 à 40) au banc d'essai.
    func createBench() {
        let n = TrainingStore.benchSize(for: samples.count)
        let ids = Set(TrainingStore.pickBench(samples, count: n))
        guard ids.count >= 5 else {
            message = "Il faut au moins 5 exemples avec un texte validé pour créer le banc d'essai."
            return
        }
        let alert = NSAlert()
        alert.messageText = "Réserver \(ids.count) exemples au banc d'essai ?"
        alert.informativeText = """
            Ces exemples ne serviront plus à entraîner : ils mesureront chaque modèle sur les mêmes \
            phrases, d'un entraînement à l'autre. Il en reste \(samples.count - ids.count) pour \
            l'entraînement. Vous pourrez retirer ou ajouter un exemple dans la liste (colonne « Banc »).
            """
        alert.addButton(withTitle: "Réserver")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        for i in samples.indices where ids.contains(samples[i].id) {
            samples[i].banc = true
            try? store.update(samples[i])
        }
    }

    /// Empreinte du banc actuel (les mesures faites sur un autre banc ne se comparent pas).
    var benchSignature: String { TrainingStore.benchSignature(benchSamples.map(\.id)) }

    /// Début du dernier entraînement d'un modèle installé : les exemples
    /// enregistrés après n'ont été vus par aucun modèle personnalisé.
    var lastTrainingStart: Date? {
        ModelCatalog.personalModels().compactMap { m -> Date? in
            let url = m.folder.appendingPathComponent("rapport.json")
            guard let end = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            else { return nil }
            return end.addingTimeInterval(-60 * (m.report?.dureeMin ?? 90))
        }.max()
    }

    /// Remplace les exemples réservés au banc par un nouveau tirage : de
    /// préférence parmi les exemples récents qu'aucun modèle n'a vus.
    func renewBench() {
        let current = Set(benchSamples.map(\.id))
        let eligible = TrainingStore.benchEligible(samples).filter { !current.contains($0.id) }
        let since = lastTrainingStart
        let fresh = since.map { d in eligible.filter { $0.date > d } } ?? eligible
        guard eligible.count >= 5 else {
            message = "Il faut au moins 5 exemples hors banc, avec un texte validé, pour en réserver de nouveaux."
            return
        }

        let alert = NSAlert()
        alert.messageText = "Choisir de nouveaux exemples réservés ?"
        alert.informativeText = """
            Les \(current.count) exemples actuels du banc reviennent à l'entraînement ; de nouveaux exemples \
            sont réservés à la mesure. Les mesures déjà faites portent sur l'ancien banc : elles restent \
            dans l'historique mais ne se comparent plus aux nouvelles (mesurez à nouveau vos modèles).
            """
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        let freshTitle = since == nil
            ? "Parmi tous les exemples hors banc (\(fresh.count))"
            : "Parmi les exemples récents, jamais vus par vos modèles (\(fresh.count))"
        popup.addItem(withTitle: freshTitle)
        if since != nil {
            popup.addItem(withTitle: "Parmi tous les exemples hors banc (\(eligible.count)) — mesure optimiste pour les modèles déjà entraînés")
        }
        if fresh.count < 5 && since != nil { popup.selectItem(at: 1) }
        popup.autoenablesItems = false
        popup.item(at: 0)?.isEnabled = fresh.count >= 5
        let field = NSTextField(string: "\(min(TrainingStore.benchSize(for: samples.count), eligible.count))")
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 60).isActive = true
        let countRow = NSStackView(views: [NSTextField(labelWithString: "Nombre d'exemples réservés :"), field])
        countRow.orientation = .horizontal
        let stack = NSStackView(views: [popup, countRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 460, height: 60)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Réserver")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let pool = popup.indexOfSelectedItem == 0 ? fresh : eligible
        let wanted = max(5, min(40, Int(field.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0))
        let ids = Set(TrainingStore.pickBench(pool, count: wanted, salt: UUID().uuidString))
        guard ids.count >= 5 else {
            message = "Pas assez d'exemples disponibles (\(ids.count)) : il en faut au moins 5."
            return
        }
        // Les mesures antérieures restent attachées à l'ancien banc
        store.signUnsignedBenchResults(benchSignature)
        for i in samples.indices {
            let on = ids.contains(samples[i].id)
            guard samples[i].isBench != on else { continue }
            samples[i].banc = on ? true : nil
            try? store.update(samples[i])
        }
        benchResults = store.loadBenchResults()
        message = "\(ids.count) nouveaux exemples réservés au banc d'essai\(ids.count < wanted ? " (tous ceux disponibles)" : "") : mesurez à nouveau vos modèles."
    }

    func setBench(_ sample: TrainingSample, _ on: Bool) {
        guard let i = samples.firstIndex(where: { $0.id == sample.id }) else { return }
        samples[i].banc = on ? true : nil
        try? store.update(samples[i])
    }

    /// Mesure le modèle actuel sur le banc d'essai, avec la chaîne complète
    /// de l'application (nettoyage, amorce, post-traitement).
    func measureBench() {
        guard !benchRunning else { return }
        let bench = benchSamples
        guard bench.count >= 5 else {
            message = "Créez d'abord le banc d'essai (au moins 5 exemples)."
            return
        }
        guard controller.beginExclusive() else {
            message = "Le moteur est occupé (dictée en cours ou modèle en chargement)."
            return
        }
        benchRunning = true
        benchProgress = 0
        benchStatus = "Préparation du son…"
        let store = self.store
        let lexicon = CriticalErrors.lexiconWords(controller.config.lexicon.terms)
        let modelName = controller.activeModel
        let mode = controller.noiseReduction
        benchTask = Task {
            defer {
                controller.endExclusive()
                benchRunning = false
            }
            let dir = await prepareCleanedAudio(bench)
            var errors = 0.0
            var graves = CriticalErrors.Report()
            var missed: [String: Int] = [:]
            var n = 0
            for (i, sample) in bench.enumerated() {
                if Task.isCancelled { benchStatus = "Mesure arrêtée"; return }
                benchStatus = "\(i + 1)/\(bench.count)"
                let url = dir?.appendingPathComponent("\(sample.id.uuidString).wav") ?? store.audioURL(sample.id)
                guard let d = try? Data(contentsOf: url), let audio = WAVFile.decode(d) else { continue }
                let text = (try? await controller.transcribeForComparison(audio)) ?? ""
                errors += TextMetrics.wordErrorRate(reference: sample.texteEcrit, hypothesis: text)
                graves.add(CriticalErrors.analyze(reference: sample.texteEcrit, hypothesis: text, lexicon: lexicon))
                for w in TargetedReading.missedWords(reference: sample.texteEcrit, hypothesis: text, lexicon: lexicon) {
                    missed[w, default: 0] += 1
                }
                n += 1
                benchProgress = Double(i + 1) / Double(bench.count)
            }
            guard n > 0 else { benchStatus = "Audio du banc illisible"; return }
            let r = BenchResult(modele: modelName, reductionBruit: mode.rawValue, exemples: n,
                                wer: errors / Double(n), graves: graves,
                                banc: TrainingStore.benchSignature(bench.map(\.id)))
            try? store.appendBenchResult(r)
            benchResults = store.loadBenchResults()
            let ww = TargetedReading.WeakWords(modele: modelName, mots: missed)
            try? store.saveWeakWords(ww)
            weakWords = ww
            benchStatus = "\(n) exemples mesurés"
        }
    }

    func cancelBench() { benchTask?.cancel() }

    // MARK: - Optimisation de la vitesse

    struct SpeedResult: Identifiable {
        let id: AppSettings.SpeedChoice
        /// Temps moyen de transcription d'un exemple (s)
        let seconds: Double
        let wer: Double
        let graves: Int
        var acceptable = true
        var isCurrent = false
    }

    @Published private(set) var speedResults: [SpeedResult] = []
    @Published private(set) var speedRunning = false
    @Published private(set) var speedProgress: Double = 0
    @Published private(set) var speedStatus = ""
    private var speedTask: Task<Void, Never>?

    /// Réglage le plus rapide sans plus d'erreurs ni plus d'erreurs graves
    /// que le réglage actuel (nil si aucun n'est nettement plus rapide).
    var bestSpeed: SpeedResult? {
        guard let current = speedResults.first(where: \.isCurrent) else { return nil }
        let best = speedResults.filter(\.acceptable).min { $0.seconds < $1.seconds }
        guard let best, !best.isCurrent, best.seconds < current.seconds * 0.95 else { return nil }
        return best
    }

    var currentSpeed: AppSettings.SpeedChoice { controller.speed }

    /// Retranscrit le banc d'essai avec plusieurs réglages et mesure, pour
    /// chacun, le temps, les erreurs et les erreurs graves.
    func optimizeSpeed() {
        guard !speedRunning else { return }
        let bench = benchSamples
        guard bench.count >= 5 else {
            message = "Créez d'abord le banc d'essai (onglet Données) : l'optimisation s'y mesure."
            return
        }
        guard controller.beginExclusive() else {
            message = "Le moteur est occupé (dictée en cours ou modèle en chargement)."
            return
        }
        speedRunning = true
        speedResults = []
        speedProgress = 0
        speedStatus = "Préparation du son…"
        let lexicon = CriticalErrors.lexiconWords(controller.config.lexicon.terms)
        let current = controller.speed
        speedTask = Task {
            defer {
                controller.endExclusive()
                speedRunning = false
            }
            let dir = await prepareCleanedAudio(bench)
            let audios: [(TrainingSample, [Float])] = bench.compactMap { s in
                let url = dir?.appendingPathComponent("\(s.id.uuidString).wav") ?? store.audioURL(s.id)
                guard let d = try? Data(contentsOf: url), let a = WAVFile.decode(d) else { return nil }
                return (s, a)
            }
            guard !audios.isEmpty else { speedStatus = "Audio du banc illisible"; return }

            // 1. Longueur du vocabulaire, avec les composants actuels
            let candidates = [current.promptMax, 200, 0]
            let prompts = candidates.enumerated().filter { i, p in !candidates[..<i].contains(p) }.map(\.element)
            var plan: [AppSettings.SpeedChoice] = prompts.map {
                AppSettings.SpeedChoice(promptMax: $0, encodeur: current.encodeur, decodeur: current.decodeur)
            }
            let total = Double(plan.count + 3)
            var step = 0.0

            @MainActor func measure(_ c: AppSettings.SpeedChoice) async -> SpeedResult? {
                do {
                    speedStatus = "\(c.label) : chargement…"
                    try await controller.loadComputeForBenchmark(.init(encoder: c.encodeur, decoder: c.decodeur))
                } catch {
                    speedStatus = "\(c.label) : impossible (\(error.localizedDescription))"
                    return nil
                }
                // Chauffe : la première transcription n'est pas chronométrée
                _ = try? await controller.transcribeForBenchmark(audios[0].1, promptMax: c.promptMax)
                var elapsed = 0.0, errors = 0.0, graves = 0
                for (i, (sample, audio)) in audios.enumerated() {
                    if Task.isCancelled { return nil }
                    speedStatus = "\(c.label) : \(i + 1)/\(audios.count)"
                    let t0 = Date()
                    let text = (try? await controller.transcribeForBenchmark(audio, promptMax: c.promptMax)) ?? ""
                    elapsed += Date().timeIntervalSince(t0)
                    errors += TextMetrics.wordErrorRate(reference: sample.texteEcrit, hypothesis: text)
                    graves += CriticalErrors.analyze(reference: sample.texteEcrit, hypothesis: text, lexicon: lexicon).erreurs.count
                    speedProgress = (step + Double(i + 1) / Double(audios.count)) / total
                }
                step += 1
                let n = Double(audios.count)
                return SpeedResult(id: c, seconds: elapsed / n, wer: errors / n, graves: graves, isCurrent: c == current)
            }

            var results: [SpeedResult] = []
            for c in plan {
                guard let r = await measure(c) else { if Task.isCancelled { break } else { continue } }
                results.append(r)
                speedResults = Self.mark(results)
            }
            // 2. Composants de calcul, avec le meilleur vocabulaire acceptable
            if !Task.isCancelled, let bestPrompt = Self.mark(results).filter(\.acceptable).min(by: { $0.seconds < $1.seconds })?.id.promptMax {
                let other = { (s: String) in s == "gpu" ? "neural" : "gpu" }
                plan = [
                    .init(promptMax: bestPrompt, encodeur: other(current.encodeur), decodeur: current.decodeur),
                    .init(promptMax: bestPrompt, encodeur: current.encodeur, decodeur: other(current.decodeur)),
                    .init(promptMax: bestPrompt, encodeur: other(current.encodeur), decodeur: other(current.decodeur)),
                ]
                for c in plan {
                    if Task.isCancelled { break }
                    guard let r = await measure(c) else { continue }
                    results.append(r)
                    speedResults = Self.mark(results)
                }
            }
            await controller.restoreComputeAfterBenchmark()
            speedProgress = 1
            if Task.isCancelled {
                speedStatus = "Optimisation arrêtée"
            } else if let b = bestSpeed, let cur = speedResults.first(where: \.isCurrent) {
                speedStatus = String(format: "Plus rapide sans perte : %.0f ms au lieu de %.0f ms par exemple",
                                     b.seconds * 1000, cur.seconds * 1000)
            } else {
                speedStatus = "Votre réglage actuel est déjà le plus rapide sans perte de qualité."
            }
        }
    }

    /// Acceptable : pas plus d'erreurs (tolérance d'arrondi) ni plus
    /// d'erreurs graves que le réglage actuel.
    static func mark(_ results: [SpeedResult]) -> [SpeedResult] {
        guard let cur = results.first(where: \.isCurrent) else { return results }
        return results.map { r in
            var r = r
            r.acceptable = r.wer <= cur.wer + 0.0005 && r.graves <= cur.graves
            return r
        }
    }

    func cancelSpeedOptimization() { speedTask?.cancel() }

    func applySpeed(_ c: AppSettings.SpeedChoice?) {
        controller.applySpeed(c)
        objectWillChange.send()
    }

    func useModel(_ name: String?) {
        controller.selectModel(name)
        objectWillChange.send()
    }

    func deleteModel(_ name: String) {
        let alert = NSAlert()
        alert.messageText = "Supprimer le modèle « \(name) » ?"
        alert.informativeText = "Les enregistrements sont conservés : vous pourrez en entraîner un autre."
        alert.addButton(withTitle: "Supprimer")
        alert.addButton(withTitle: "Annuler")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ModelCatalog.delete(name)
        objectWillChange.send()
    }
}
