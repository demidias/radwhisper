import Foundation

/// Dictée gardée (audio brut + textes) pour être associée plus tard au
/// compte rendu corrigé dans un autre logiciel (traitement de texte, RIS).
public struct ArchivedDictation: Codable, Identifiable, Equatable, Sendable {
    /// Morceau de la dictée : position dans l'audio et texte inséré
    public struct Segment: Codable, Equatable, Sendable {
        /// Début et fin dans l'audio (échantillons à 16 kHz)
        public var debut: Int
        public var fin: Int
        /// Transcription brute de Whisper
        public var brut: String
        /// Texte inséré (après post-traitement)
        public var texte: String
        public init(debut: Int, fin: Int, brut: String, texte: String) {
            self.debut = debut
            self.fin = fin
            self.brut = brut
            self.texte = texte
        }
        public var seconds: Double { Double(fin - debut) / 16_000 }
    }

    public var id: UUID
    public var date: Date
    public var duree: Double
    public var application: String?
    public var segments: [Segment]

    public init(id: UUID = UUID(), date: Date = Date(), duree: Double, application: String?, segments: [Segment]) {
        self.id = id
        self.date = date
        self.duree = duree
        self.application = application
        self.segments = segments
    }

    public var text: String { segments.map(\.texte).joined(separator: " ") }
}

/// Retrouve, dans un compte rendu corrigé ailleurs, le passage qui
/// correspond à un morceau dicté (alignement local mot à mot).
public enum CorrectedTextMatcher {

    public struct Match: Equatable, Sendable {
        /// Passage du compte rendu corrigé (forme écrite, ponctuation comprise)
        public var text: String
        public var range: NSRange
        /// Part des mots identiques (0…1) entre la dictée et le passage
        public var similarity: Double
        /// Erreurs graves entre ce qui a été dicté et le texte corrigé
        /// (côté, chiffres, négations) : la correction peut être un changement
        /// d'avis plutôt qu'une erreur de reconnaissance → à vérifier
        public var criticalChanges: [CriticalErrors.Erreur]
        /// Rien n'a été corrigé dans ce passage
        public var identical: Bool
    }

    struct Word {
        var key: String
        var range: NSRange
    }

    private static let wordRx = Rx("[\\p{L}\\p{N}]+(?:['’\\-][\\p{L}\\p{N}]+)*")

    static func words(_ text: String) -> [Word] {
        let ns = text as NSString
        return wordRx.matches(text).map { m in
            Word(key: ns.substring(with: m.range).folding(options: [.caseInsensitive, .diacriticInsensitive],
                                                          locale: Locale(identifier: "fr_FR"))
                    .replacingOccurrences(of: "’", with: "'"),
                 range: m.range)
        }
    }

    /// Passage de `corrected` qui correspond le mieux à `hypothesis`, s'il
    /// est assez ressemblant (≥ `minSimilarity` des mots identiques).
    public static func locate(_ hypothesis: String, in corrected: String, minSimilarity: Double = 0.6) -> Match? {
        let h = words(hypothesis), c = words(corrected)
        guard h.count >= 2, !c.isEmpty else { return nil }
        let n = h.count, m = c.count
        // Smith-Waterman : identique +2, différent −1, mot ajouté/omis −1
        var score = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        var best = (0, 0, 0)
        for i in 1...n {
            for j in 1...m {
                let diag = score[i - 1][j - 1] + (h[i - 1].key == c[j - 1].key ? 2 : -1)
                let s = max(0, diag, score[i - 1][j] - 1, score[i][j - 1] - 1)
                score[i][j] = s
                if s > best.0 { best = (s, i, j) }
            }
        }
        guard best.0 > 0 else { return nil }
        // Remontée : début du passage et mots identiques
        var i = best.1, j = best.2, same = 0
        let endJ = j
        while i > 0 && j > 0 && score[i][j] > 0 {
            let s = score[i][j]
            if s == score[i - 1][j - 1] + (h[i - 1].key == c[j - 1].key ? 2 : -1) {
                if h[i - 1].key == c[j - 1].key { same += 1 }
                i -= 1; j -= 1
            } else if s == score[i - 1][j] - 1 {
                i -= 1
            } else {
                j -= 1
            }
        }
        let startJ = j   // premier mot du passage : c[startJ]
        let spanCount = endJ - startJ
        guard spanCount > 0 else { return nil }
        let similarity = Double(same) / Double(max(n, spanCount))
        guard similarity >= minSimilarity, same >= min(3, n) else { return nil }

        // Texte du passage, ponctuation finale comprise (« normale. »)
        let ns = corrected as NSString
        let start = c[startJ].range.location
        var end = NSMaxRange(c[endJ - 1].range)
        let trailing = CharacterSet(charactersIn: ".,;:!?…)»")
        let highPunct = CharacterSet(charactersIn: ";:!?»")
        let spaces = CharacterSet(charactersIn: " \u{00A0}\u{202F}")
        func scalar(_ k: Int) -> Unicode.Scalar? { k < ns.length ? Unicode.Scalar(ns.character(at: k)) : nil }
        while let u = scalar(end) {
            if trailing.contains(u) {
                end += 1
            } else if spaces.contains(u), let v = scalar(end + 1), highPunct.contains(v) {
                end += 2
            } else {
                break
            }
        }
        let range = NSRange(location: start, length: end - start)
        let text = ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        let critical = CriticalErrors.analyze(reference: text, hypothesis: hypothesis).erreurs
        let identical = TextMetrics.words(text) == TextMetrics.words(hypothesis)
        return Match(text: text, range: range, similarity: similarity, criticalChanges: critical, identical: identical)
    }
}
