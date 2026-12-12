import Foundation

/// Lecture ciblée : les mots que le modèle rate sur le banc d'essai, et les
/// passages du corpus qui les contiennent, pour enregistrer là où ça coince.
public enum TargetedReading {

    /// Mots difficiles relevés lors d'une mesure du banc d'essai.
    public struct WeakWords: Codable, Equatable, Sendable {
        public var date = Date()
        public var modele: String
        /// mot (minuscules) → nombre de fois où il a été raté
        public var mots: [String: Int]

        public init(modele: String, mots: [String: Int]) {
            self.modele = modele
            self.mots = mots
        }

        /// Du plus raté au moins raté.
        public var ranked: [(String, Int)] {
            mots.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map { ($0.key, $0.value) }
        }
    }

    /// Mots attendus mal reconnus (remplacés ou omis). Seuls les mots qui
    /// comptent sont gardés : critiques (côté, chiffre, négation, lexique)
    /// ou d'au moins 5 lettres (pas « dans », « avec »…).
    public static func missedWords(reference: String, hypothesis: String, lexicon: Set<String> = []) -> [String] {
        let r = TextMetrics.words(reference), h = TextMetrics.words(hypothesis)
        var out: [String] = []
        for (a, b) in CriticalErrors.align(r, h) {
            guard let x = a, x != b else { continue }
            if CriticalErrors.category(x, lexicon: lexicon) != nil || (x.count >= 5 && !x.contains(where: \.isNumber)) {
                out.append(x)
            }
        }
        return out
    }

    public struct Candidate: Equatable, Sendable {
        public var index: Int
        /// Mots difficiles présents dans le passage, du plus raté au moins raté
        public var words: [String]
        public var score: Int
    }

    /// Classe des passages (textes) selon les mots difficiles qu'ils
    /// contiennent : chaque mot distinct compte pour son nombre d'échecs.
    /// Les passages sans mot difficile sont écartés.
    public static func rank(_ passages: [String], weak: [String: Int]) -> [Candidate] {
        guard !weak.isEmpty else { return [] }
        var out: [Candidate] = []
        for (i, p) in passages.enumerated() {
            let present = Set(TextMetrics.words(p)).filter { weak[$0] != nil }
            guard !present.isEmpty else { continue }
            let sorted = present.sorted { (weak[$0]!, $1) > (weak[$1]!, $0) }
            out.append(Candidate(index: i, words: sorted, score: present.reduce(0) { $0 + weak[$1]! }))
        }
        // Score décroissant ; à égalité, ordre du corpus
        return out.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
    }
}
