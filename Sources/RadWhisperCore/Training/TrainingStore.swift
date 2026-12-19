import Foundation

/// Compte rendu du corpus de lecture.
public struct CorpusReport: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var titre: String
    public var type: String
    public var texte: String
    public var dateAjout: Date
    /// Modèle de style pour l'IA externe (mise en page à imiter). Absent = non.
    public var modeleStyle: Bool?

    public init(id: UUID = UUID(), titre: String, type: String, texte: String, dateAjout: Date = Date(),
                modeleStyle: Bool? = nil) {
        self.id = id
        self.modeleStyle = modeleStyle
        self.titre = titre
        self.type = type
        self.texte = texte
        self.dateAjout = dateAjout
    }

    public static let types = ["Scanner", "Échographie", "IRM", "Radiographie", "Autre"]

    /// Devine le type d'examen d'après le titre et le début du texte.
    public static func guessType(title: String, text: String) -> String {
        let s = (title + " " + String(text.prefix(300))).normalizedForMatching
        let rules: [(String, [String])] = [
            ("IRM", ["irm", "resonance magnetique", "t1", "t2", "flair"]),
            ("Scanner", ["scanner", "tdm", "tomodensitometrie", "angioscanner", "uroscanner"]),
            ("Échographie", ["echographie", "echo", "doppler", "echographique"]),
            ("Radiographie", ["radiographie", "radio", "cliche", "incidence"]),
        ]
        let words = Set(s.split(separator: " ").map(String.init))
        for (type, keys) in rules where keys.contains(where: { k in k.contains(" ") ? s.contains(k) : words.contains(k) }) {
            return type
        }
        return "Autre"
    }
}

/// Exemple d'entraînement : un enregistrement et le texte qu'il aurait fallu produire.
public struct TrainingSample: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var date: Date
    /// "lecture" (passage d'un compte rendu) ou "dictee" (dictée corrigée)
    public var source: String
    public var rapportId: UUID?
    public var segment: Int?
    /// Texte final validé (forme écrite)
    public var texteEcrit: String
    /// Ce que Whisper doit apprendre à transcrire (forme dite)
    public var texteCible: String
    /// Ce que Whisper a entendu au moment de l'enregistrement
    public var texteEntendu: String
    public var duree: Double
    /// Taux d'erreur du modèle utilisé lors de l'enregistrement
    public var wer: Double?
    /// Réservé au banc d'essai : sert à mesurer, jamais à entraîner
    public var banc: Bool?

    public var isBench: Bool { banc == true }

    public init(id: UUID = UUID(), date: Date = Date(), source: String, rapportId: UUID? = nil, segment: Int? = nil,
                texteEcrit: String, texteCible: String, texteEntendu: String, duree: Double, wer: Double?) {
        self.id = id
        self.date = date
        self.source = source
        self.rapportId = rapportId
        self.segment = segment
        self.texteEcrit = texteEcrit
        self.texteCible = texteCible
        self.texteEntendu = texteEntendu
        self.duree = duree
        self.wer = wer
    }
}

/// Mesure d'un modèle sur le banc d'essai, avec la chaîne complète de
/// l'application (nettoyage du son, amorce, post-traitement).
public struct BenchResult: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var date = Date()
    public var modele: String
    public var reductionBruit: String
    public var exemples: Int
    /// Taux d'erreur sur les mots (texte final vs texte écrit validé)
    public var wer: Double
    public var graves: CriticalErrors.Report
    /// Empreinte des exemples du banc au moment de la mesure : deux mesures
    /// ne se comparent que sur le même banc (absent : mesure ancienne).
    public var banc: String?

    public init(modele: String, reductionBruit: String, exemples: Int, wer: Double, graves: CriticalErrors.Report,
                banc: String? = nil) {
        self.banc = banc
        self.modele = modele
        self.reductionBruit = reductionBruit
        self.exemples = exemples
        self.wer = wer
        self.graves = graves
    }

    /// Erreurs graves pour 100 mots critiques
    public var graveRate: Double {
        Double(graves.erreurs.count) / Double(max(1, graves.motsCritiques))
    }
}

/// Stockage local des données d'entraînement :
///
///     entrainement/
///       corpus.json                 comptes rendus
///       echantillons/<id>.wav       audio 16 kHz mono
///       echantillons/<id>.json      métadonnées (TrainingSample)
///       audio-nettoye/<réglage>/    audio nettoyé pour l'entraînement
///       banc-essai.json             mesures sur le banc d'essai
///       mots-difficiles.json        mots ratés lors de la dernière mesure
///       synthese/<clé>.wav|.json    passages lus par une voix du Mac
///       amorce.txt                  amorce de dictée donnée à l'entraînement
///       dictees/<id>.wav|.json      dictées gardées quelques jours (comptes
///                                   rendus corrigés dans un autre logiciel)
///
/// Le dossier est exclu des sauvegardes Time Machine (données de santé).
public final class TrainingStore: @unchecked Sendable {
    public let root: URL
    private let fm = FileManager.default
    private let lock = NSLock()

    public var samplesDirectory: URL { root.appendingPathComponent("echantillons", isDirectory: true) }
    private var corpusURL: URL { root.appendingPathComponent("corpus.json") }

    public init(root: URL) {
        self.root = root
        try? fm.createDirectory(at: samplesDirectory, withIntermediateDirectories: true)
        #if os(macOS)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var r = root
        try? r.setResourceValues(values)
        #endif
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    // MARK: Corpus

    public func loadCorpus() -> [CorpusReport] {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: corpusURL) else { return [] }
        return (try? Self.decoder.decode([CorpusReport].self, from: d)) ?? []
    }

    public func saveCorpus(_ reports: [CorpusReport]) throws {
        lock.lock(); defer { lock.unlock() }
        try Self.encoder.encode(reports).write(to: corpusURL, options: .atomic)
    }

    // MARK: Échantillons

    @discardableResult
    public func addSample(_ sample: TrainingSample, audio: [Float]) throws -> TrainingSample {
        lock.lock(); defer { lock.unlock() }
        try WAVFile.encode(audio).write(to: audioURL(sample.id), options: .atomic)
        try Self.encoder.encode(sample).write(to: metaURL(sample.id), options: .atomic)
        return sample
    }

    public func update(_ sample: TrainingSample) throws {
        lock.lock(); defer { lock.unlock() }
        try Self.encoder.encode(sample).write(to: metaURL(sample.id), options: .atomic)
    }

    public func samples() -> [TrainingSample] {
        lock.lock(); defer { lock.unlock() }
        guard let files = try? fm.contentsOfDirectory(at: samplesDirectory, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? Self.decoder.decode(TrainingSample.self, from: Data(contentsOf: $0)) }
            .filter { fm.fileExists(atPath: audioURL($0.id).path) }
            .sorted { $0.date > $1.date }
    }

    public func delete(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? fm.removeItem(at: audioURL(id))
        try? fm.removeItem(at: metaURL(id))
        for dir in (try? fm.contentsOfDirectory(at: cleanedRoot, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: dir.appendingPathComponent("\(id.uuidString).wav"))
        }
    }

    // MARK: Audio nettoyé (même son qu'en dictée)

    /// entrainement/audio-nettoye/<réglage>/<id>.wav
    public var cleanedRoot: URL { root.appendingPathComponent("audio-nettoye", isDirectory: true) }

    public func cleanedDirectory(_ key: String) -> URL {
        cleanedRoot.appendingPathComponent(key, isDirectory: true)
    }

    // MARK: Banc d'essai

    /// Taille conseillée : un quart des exemples, entre 10 et 40.
    public static func benchSize(for count: Int) -> Int {
        min(40, max(10, Int((Double(count) * 0.25).rounded())))
    }

    /// Exemples pouvant servir au banc : texte écrit de référence, ≤ 29,5 s.
    public static func benchEligible(_ samples: [TrainingSample]) -> [TrainingSample] {
        samples.filter { !$0.texteEcrit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.duree <= 29.5 }
    }

    /// Choix des exemples du banc : dictées et lectures mêlées, tirées dans
    /// un ordre stable (empreinte de l'identifiant). Un autre `salt` donne un
    /// autre tirage ; `excluding` écarte des exemples (banc précédent).
    public static func pickBench(_ samples: [TrainingSample], count: Int, salt: String = "",
                                 excluding: Set<UUID> = []) -> [UUID] {
        func key(_ id: UUID) -> UInt64 {   // FNV-1a
            var h: UInt64 = 0xcbf2_9ce4_8422_2325
            for b in (salt + id.uuidString).utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
            return h
        }
        return benchEligible(samples).filter { !excluding.contains($0.id) }
            .sorted { key($0.id) < key($1.id) }
            .prefix(count).map(\.id)
    }

    /// Empreinte d'un ensemble d'exemples du banc (indépendante de l'ordre).
    public static func benchSignature(_ ids: [UUID]) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in ids.map(\.uuidString).sorted().joined(separator: ",").utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 16)
    }

    /// Résultats des mesures sur le banc d'essai (du plus ancien au plus récent).
    private var benchResultsURL: URL { root.appendingPathComponent("banc-essai.json") }

    public func loadBenchResults() -> [BenchResult] {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: benchResultsURL) else { return [] }
        return (try? Self.decoder.decode([BenchResult].self, from: d)) ?? []
    }

    /// Attribue au banc `signature` les mesures faites avant que les mesures
    /// ne portent l'empreinte de leur banc.
    public func signUnsignedBenchResults(_ signature: String) {
        var all = loadBenchResults()
        guard all.contains(where: { $0.banc == nil }) else { return }
        for i in all.indices where all[i].banc == nil { all[i].banc = signature }
        lock.lock(); defer { lock.unlock() }
        try? Self.encoder.encode(all).write(to: benchResultsURL, options: .atomic)
    }

    public func appendBenchResult(_ r: BenchResult) throws {
        var all = loadBenchResults()
        all.append(r)
        if all.count > 50 { all.removeFirst(all.count - 50) }
        lock.lock(); defer { lock.unlock() }
        try Self.encoder.encode(all).write(to: benchResultsURL, options: .atomic)
    }

    // MARK: Lecture ciblée

    private var weakWordsURL: URL { root.appendingPathComponent("mots-difficiles.json") }

    public func loadWeakWords() -> TargetedReading.WeakWords? {
        lock.lock(); defer { lock.unlock() }
        guard let d = try? Data(contentsOf: weakWordsURL) else { return nil }
        return try? Self.decoder.decode(TargetedReading.WeakWords.self, from: d)
    }

    public func saveWeakWords(_ w: TargetedReading.WeakWords) throws {
        lock.lock(); defer { lock.unlock() }
        try Self.encoder.encode(w).write(to: weakWordsURL, options: .atomic)
    }

    // MARK: Exemples de synthèse (décodeur seulement)

    public var syntheticDirectory: URL { root.appendingPathComponent("synthese", isDirectory: true) }
    public var promptURL: URL { root.appendingPathComponent("amorce.txt") }

    /// Métadonnées d'un exemple de synthèse (lu par l'entraînement).
    public struct SyntheticSample: Codable, Equatable, Sendable {
        public var texteEcrit: String
        public var texteCible: String
        public var voix: String
        public var rapportId: UUID?
        public var segment: Int?
        public init(texteEcrit: String, texteCible: String, voix: String, rapportId: UUID?, segment: Int?) {
            self.texteEcrit = texteEcrit
            self.texteCible = texteCible
            self.voix = voix
            self.rapportId = rapportId
            self.segment = segment
        }
    }

    /// Clé stable d'un passage de synthèse (texte dit + voix) : un passage
    /// déjà synthétisé n'est pas refait.
    public static func syntheticKey(spoken: String, voice: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in (voice + "\u{1F}" + spoken).utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 16)
    }

    public func syntheticKeys() -> Set<String> {
        let files = (try? fm.contentsOfDirectory(at: syntheticDirectory, includingPropertiesForKeys: nil)) ?? []
        return Set(files.filter { $0.pathExtension == "wav" }.map { $0.deletingPathExtension().lastPathComponent })
    }

    public func saveSynthetic(_ meta: SyntheticSample, key: String) throws {
        try Self.encoder.encode(meta).write(to: syntheticDirectory.appendingPathComponent("\(key).json"), options: .atomic)
    }

    /// Retire les exemples de synthèse qui ne correspondent plus au corpus.
    public func pruneSynthetic(keeping keys: Set<String>) {
        let files = (try? fm.contentsOfDirectory(at: syntheticDirectory, includingPropertiesForKeys: nil)) ?? []
        for f in files where !keys.contains(f.deletingPathExtension().lastPathComponent) {
            try? fm.removeItem(at: f)
        }
    }

    // MARK: Dictées gardées (comptes rendus corrigés ailleurs)

    public var dictationsDirectory: URL { root.appendingPathComponent("dictees", isDirectory: true) }

    public func archiveDictation(_ d: ArchivedDictation, audio: [Float]) throws {
        lock.lock(); defer { lock.unlock() }
        try fm.createDirectory(at: dictationsDirectory, withIntermediateDirectories: true)
        try WAVFile.encode(audio).write(to: dictationsDirectory.appendingPathComponent("\(d.id.uuidString).wav"), options: .atomic)
        try Self.encoder.encode(d).write(to: dictationsDirectory.appendingPathComponent("\(d.id.uuidString).json"), options: .atomic)
    }

    /// Dictées gardées, de la plus récente à la plus ancienne.
    public func archivedDictations() -> [ArchivedDictation] {
        lock.lock(); defer { lock.unlock() }
        let files = (try? fm.contentsOfDirectory(at: dictationsDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? Self.decoder.decode(ArchivedDictation.self, from: Data(contentsOf: $0)) }
            .filter { fm.fileExists(atPath: dictationsDirectory.appendingPathComponent("\($0.id.uuidString).wav").path) }
            .sorted { $0.date > $1.date }
    }

    public func archivedAudio(_ id: UUID) -> [Float]? {
        guard let d = try? Data(contentsOf: dictationsDirectory.appendingPathComponent("\(id.uuidString).wav")) else { return nil }
        return WAVFile.decode(d)
    }

    public func deleteArchivedDictation(_ id: UUID) {
        lock.lock(); defer { lock.unlock() }
        try? fm.removeItem(at: dictationsDirectory.appendingPathComponent("\(id.uuidString).wav"))
        try? fm.removeItem(at: dictationsDirectory.appendingPathComponent("\(id.uuidString).json"))
    }

    /// Supprime les dictées gardées plus anciennes que `days` jours (toutes si 0).
    public func purgeArchivedDictations(olderThanDays days: Int, now: Date = Date()) {
        let limit = now.addingTimeInterval(-Double(max(0, days)) * 86_400)
        for d in archivedDictations() where days <= 0 || d.date < limit { deleteArchivedDictation(d.id) }
    }

    public func deleteAllSamples() {
        lock.lock(); defer { lock.unlock() }
        try? fm.removeItem(at: samplesDirectory)
        try? fm.createDirectory(at: samplesDirectory, withIntermediateDirectories: true)
    }

    public func audioURL(_ id: UUID) -> URL { samplesDirectory.appendingPathComponent("\(id.uuidString).wav") }
    private func metaURL(_ id: UUID) -> URL { samplesDirectory.appendingPathComponent("\(id.uuidString).json") }

    // MARK: Statistiques

    public struct Stats: Equatable, Sendable {
        public var count = 0
        public var seconds = 0.0
        public var readingSeconds = 0.0
        public var dictationSeconds = 0.0
        public var meanWER: Double?
    }

    public static func stats(_ samples: [TrainingSample]) -> Stats {
        var s = Stats()
        var wers: [Double] = []
        for x in samples {
            s.count += 1
            s.seconds += x.duree
            if x.source == "lecture" { s.readingSeconds += x.duree } else { s.dictationSeconds += x.duree }
            if let w = x.wer { wers.append(w) }
        }
        if !wers.isEmpty { s.meanWER = wers.reduce(0, +) / Double(wers.count) }
        return s
    }
}
