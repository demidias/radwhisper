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

/// Stockage local des données d'entraînement :
///
///     entrainement/
///       corpus.json                 comptes rendus
///       echantillons/<id>.wav       audio 16 kHz mono
///       echantillons/<id>.json      métadonnées (TrainingSample)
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
