import Foundation

/// Mesures de qualité et détection des corrections.
public enum TextMetrics {

    /// Mots comparables : minuscules, accents conservés, ponctuation retirée.
    public static func words(_ s: String) -> [String] {
        let lowered = s.lowercased()
        let cleaned = lowered.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) || $0 == "'" || $0 == "’" || $0 == "-" ? Character($0) : " "
        }
        return String(cleaned).split(separator: " ").map { $0.replacingOccurrences(of: "’", with: "'") }
            .filter { !$0.isEmpty && $0 != "-" }
    }

    /// Taux d'erreur sur les mots (0 = parfait). Distance d'édition / mots de référence.
    public static func wordErrorRate(reference: String, hypothesis: String) -> Double {
        let r = words(reference), h = words(hypothesis)
        if r.isEmpty { return h.isEmpty ? 0 : 1 }
        return Double(editDistance(r, h)) / Double(r.count)
    }

    static func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }

    public struct Correction: Hashable, Sendable {
        public let from: String
        public let to: String
        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    /// Remplacements effectués par l'utilisateur entre le texte proposé et le
    /// texte corrigé (groupes de 1 à 4 mots), candidats pour le lexique.
    public static func corrections(original: String, corrected: String) -> [Correction] {
        func tokens(_ s: String) -> [String] {
            s.split(whereSeparator: { $0.isWhitespace }).map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?…()«»\"“”"))
            }.filter { !$0.isEmpty }
        }
        let a = tokens(original), b = tokens(corrected)
        // Plus longue sous-séquence commune (comparaison exacte : la casse compte)
        var lcs = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        if !a.isEmpty && !b.isEmpty {
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    lcs[i][j] = a[i] == b[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
                }
            }
        }
        var out: [Correction] = []
        var i = 0, j = 0
        var delSpan: [String] = [], insSpan: [String] = []
        func flush() {
            if !delSpan.isEmpty && !insSpan.isEmpty && delSpan.count <= 4 && insSpan.count <= 4 {
                let c = Correction(from: delSpan.joined(separator: " "), to: insSpan.joined(separator: " "))
                if c.from != c.to && !out.contains(c) { out.append(c) }
            }
            delSpan = []
            insSpan = []
        }
        while i < a.count || j < b.count {
            if i < a.count && j < b.count && a[i] == b[j] {
                flush()
                i += 1
                j += 1
            } else if j < b.count && (i == a.count || lcs[i][j + 1] >= lcs[i + 1][j]) {
                insSpan.append(b[j])
                j += 1
            } else {
                delSpan.append(a[i])
                i += 1
            }
        }
        flush()
        return out
    }
}

/// WAV PCM 16 bits mono (format lu par l'entraînement et par AVAudioPlayer).
public enum WAVFile {
    public static func encode(_ samples: [Float], sampleRate: Int = 16_000) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let dataSize = UInt32(samples.count * 2)
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataSize)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataSize)
        d.reserveCapacity(d.count + samples.count * 2)
        for s in samples {
            let v = Int16(max(-1, min(1, s)) * 32767)
            withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
        }
        return d
    }

    public static func decode(_ data: Data) -> [Float]? {
        guard data.count >= 44, String(decoding: data[0..<4], as: UTF8.self) == "RIFF" else { return nil }
        let bytes = [UInt8](data[44...])
        var out: [Float] = []
        out.reserveCapacity(bytes.count / 2)
        var k = 0
        while k + 1 < bytes.count {
            let v = Int16(bitPattern: UInt16(bytes[k]) | UInt16(bytes[k + 1]) << 8)
            out.append(Float(v) / 32767)
            k += 2
        }
        return out
    }
}

/// Erreurs graves d'une transcription : celles qui changent le sens d'un
/// compte rendu (côté, chiffres et mesures, négations, termes du lexique).
///
/// Les mots sont alignés (distance d'édition) ; une erreur est grave quand
/// un mot critique attendu est remplacé ou omis, ou quand un mot critique
/// apparaît à tort.
public enum CriticalErrors {
    public enum Category: String, Codable, Sendable, CaseIterable {
        case cote, chiffre, negation, lexique
        public var label: String {
            switch self {
            case .cote: return "côté"
            case .chiffre: return "chiffre"
            case .negation: return "négation"
            case .lexique: return "terme du lexique"
            }
        }
    }

    public struct Erreur: Codable, Equatable, Sendable {
        public var categorie: Category
        /// Mot attendu ("" : mot ajouté à tort)
        public var attendu: String
        /// Mot obtenu ("" : mot omis)
        public var obtenu: String
    }

    public struct Report: Codable, Equatable, Sendable {
        /// Mots critiques dans le texte attendu
        public var motsCritiques = 0
        public var erreurs: [Erreur] = []
        public init() {}
        public mutating func add(_ r: Report) {
            motsCritiques += r.motsCritiques
            erreurs += r.erreurs
        }
    }

    static let sides: Set<String> = [
        "droit", "droite", "droits", "droites", "gauche", "gauches",
        "bilatéral", "bilatérale", "bilatéraux", "bilatérales",
        "homolatéral", "homolatérale", "controlatéral", "controlatérale",
    ]
    static let negations: Set<String> = [
        "pas", "sans", "absence", "aucun", "aucune", "ni", "non", "négatif", "négative", "négatifs", "négatives",
    ]
    static let numberWords: Set<String> = [
        "deux", "trois", "quatre", "cinq", "six", "sept", "huit", "neuf", "dix", "onze", "douze", "treize",
        "quatorze", "quinze", "seize", "vingt", "trente", "quarante", "cinquante", "soixante", "cent", "mille",
    ]

    /// Mots (≥ 4 lettres) des termes du lexique, en minuscules.
    public static func lexiconWords(_ terms: [String]) -> Set<String> {
        Set(terms.flatMap { TextMetrics.words($0) }.filter { $0.count >= 4 })
    }

    public static func category(_ w: String, lexicon: Set<String>) -> Category? {
        if sides.contains(w) { return .cote }
        if negations.contains(w) { return .negation }
        if w.contains(where: \.isNumber) || numberWords.contains(w) { return .chiffre }
        if lexicon.contains(w) { return .lexique }
        return nil
    }

    public static func analyze(reference: String, hypothesis: String, lexicon: Set<String> = []) -> Report {
        let r = TextMetrics.words(reference), h = TextMetrics.words(hypothesis)
        var report = Report()
        report.motsCritiques = r.filter { category($0, lexicon: lexicon) != nil }.count
        for (a, b) in align(r, h) {
            switch (a, b) {
            case let (x?, y?) where x != y:
                if let c = category(x, lexicon: lexicon) ?? category(y, lexicon: lexicon) {
                    report.erreurs.append(Erreur(categorie: c, attendu: x, obtenu: y))
                }
            case let (x?, nil):
                if let c = category(x, lexicon: lexicon) { report.erreurs.append(Erreur(categorie: c, attendu: x, obtenu: "")) }
            case let (nil, y?):
                if let c = category(y, lexicon: lexicon) { report.erreurs.append(Erreur(categorie: c, attendu: "", obtenu: y)) }
            default:
                break
            }
        }
        return report
    }

    /// Alignement mot à mot (nil = omission / ajout).
    static func align(_ a: [String], _ b: [String]) -> [(String?, String?)] {
        let n = a.count, m = b.count
        var d = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = i }
        for j in 0...m { d[0][j] = j }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                }
            }
        }
        var out: [(String?, String?)] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0 && j > 0 && d[i][j] == d[i - 1][j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1) {
                out.append((a[i - 1], b[j - 1])); i -= 1; j -= 1
            } else if i > 0 && d[i][j] == d[i - 1][j] + 1 {
                out.append((a[i - 1], nil)); i -= 1
            } else {
                out.append((nil, b[j - 1])); j -= 1
            }
        }
        return out.reversed()
    }
}
