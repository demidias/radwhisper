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
    @Published var readingIndex = 0
    @Published var heardText = ""
    @Published var heardWER: Double?
    private var lastTake: DictationController.WorkshopTake?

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
        reload()
    }

    func reload() {
        corpus = store.loadCorpus().sorted { $0.dateAjout > $1.dateAjout }
        samples = store.samples()
        if selectedReportID == nil { selectedReportID = corpus.first?.id }
    }

    var stats: TrainingStore.Stats { TrainingStore.stats(samples) }

    // MARK: - Corpus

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

    private func saveCorpus() {
        do { try store.saveCorpus(corpus) } catch { message = "Enregistrement impossible : \(error.localizedDescription)" }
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
    }

    /// Passages non encore lus du (ou des) compte(s) rendu(s) choisi(s).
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
        return out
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
        save(sample, audio: take.audio)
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
        save(sample, audio: take.audio)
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

    private func save(_ sample: TrainingSample, audio: [Float]) {
        do {
            try store.addSample(sample, audio: audio)
            samples.insert(sample, at: 0)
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

    private func play(data: Data) {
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

    // MARK: - Entraînement

    func startTraining() {
        let alert = NSAlert()
        alert.messageText = "Entraîner un modèle personnalisé ?"
        alert.informativeText = """
            \(samples.count) exemples, \(Int(stats.seconds / 60)) min d'audio. Durée : 20 min à 1 h \
            (davantage la première fois, le temps d'installer les outils). Le Mac reste utilisable ; \
            branchez-le sur secteur.

            Vos enregistrements ne quittent pas ce Mac : seuls les logiciels Python et le modèle \
            Whisper public sont téléchargés.
            """
        alert.addButton(withTitle: "Entraîner")
        alert.addButton(withTitle: "Annuler")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        training.start()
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
