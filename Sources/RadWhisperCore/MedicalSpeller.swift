import Foundation

/// Correction orthographique du vocabulaire médical (dictionnaire de
/// radiologie + vocabulaire du lexique + dictionnaire personnel).
///
/// Un mot est corrigé seulement s'il n'est pas déjà un terme du dictionnaire,
/// s'il n'est pas un mot français courant (correcteur du système, quand il
/// est disponible) et s'il ne ressemble qu'à un seul terme :
///
/// 1. même « squelette » : accents, lettres doublées, ph/f, th/t, y/i
///    (« spondylolisthesis » → « spondylolisthésis », « cholecystite » →
///    « cholécystite », « hypoechogene » → « hypoéchogène ») ;
/// 2. mots longs (≥ 9 lettres) : une seule lettre de différence sur le
///    squelette (« pneumatose » ← « pneumathose », « adénopahtie » non : 2).
///
/// Pluriels et féminins (-s, -x, -e, -es) suivent le terme corrigé.
public struct MedicalSpeller: Sendable {
    /// Squelette → terme (nil si plusieurs termes différents : ambigu).
    private let index: [String: String?]
    /// Termes exacts (minuscules) : jamais corrigés.
    private let known: Set<String>
    /// Squelettes des termes longs, pour la recherche approchée.
    private let longKeys: [String]
    /// Mot du français courant ? (correcteur du système, fourni par l'app)
    public var isCommonWord: (@Sendable (String) -> Bool)?

    public static let empty = MedicalSpeller(terms: [])
    static let minLength = 5
    static let fuzzyMinLength = 9

    public var count: Int { known.count }

    public init(terms: [String]) {
        var index: [String: String?] = [:]
        var known = Set<String>()
        for raw in terms {
            let t = raw.trimmingCharacters(in: .whitespaces)
            // Mots simples uniquement (les expressions relèvent du lexique)
            guard t.count >= Self.minLength, !t.contains(" "), t.first.map({ $0.isLetter }) == true else { continue }
            let lower = t.lowercased()
            guard known.insert(lower).inserted else { continue }
            let k = Self.skeleton(lower)
            if let existing = index[k] {
                if existing != t { index[k] = .some(nil) }   // ambigu
            } else {
                index[k] = .some(t)
            }
        }
        self.index = index
        self.known = known
        self.longKeys = index.keys.filter { $0.count >= Self.fuzzyMinLength - 1 }.sorted()
    }

    /// Lit un fichier de termes : un par ligne, « # » pour les commentaires.
    public static func parse(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let l = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return l.isEmpty ? nil : l
        }
    }

    /// Clé de comparaison : minuscules, sans accents, ph→f, th→t, y→i,
    /// lettres doublées réduites.
    static func skeleton(_ s: String) -> String {
        var t = s.lowercased().folding(options: [.diacriticInsensitive], locale: Locale(identifier: "fr_FR"))
        t = t.replacingOccurrences(of: "œ", with: "oe").replacingOccurrences(of: "æ", with: "ae")
        t = t.replacingOccurrences(of: "ph", with: "f").replacingOccurrences(of: "th", with: "t")
            .replacingOccurrences(of: "y", with: "i")
        var out = ""
        for c in t where c.isLetter || c == "-" {
            if out.last != c { out.append(c) }
        }
        return out
    }

    static let wordRx = Rx("\\p{L}[\\p{L}\\-]*\\p{L}")

    /// Corrige les mots du texte.
    public func correct(_ text: String) -> String {
        guard !known.isEmpty else { return text }
        return Self.wordRx.replace(text) { m, ns in
            let word = ns.substring(with: m.range)
            return correction(of: word) ?? word
        }
    }

    /// Terme corrigé pour ce mot, ou nil.
    public func correction(of word: String) -> String? {
        guard word.count >= Self.minLength else { return nil }
        // Acronymes et noms propres en capitales (IRM, BI-RADS) : intouchables
        let letters = word.filter(\.isLetter)
        if letters.count > 1 && letters.allSatisfy({ $0.isUppercase }) { return nil }
        let lower = word.lowercased()
        if known.contains(lower) { return nil }
        if let common = isCommonWord, common(word) { return nil }

        // Le mot tel quel, puis sans sa terminaison de pluriel / féminin
        let stems: [(stem: String, suffix: String)] = ["", "s", "x", "es", "e"].compactMap { suffix in
            guard suffix.isEmpty || (lower.hasSuffix(suffix) && lower.count - suffix.count >= Self.minLength) else { return nil }
            let stem = String(lower.dropLast(suffix.count))
            // Féminin à consonne doublée (-elle, -enne, -ette) : pas de découpe,
            // sinon « artérielle » deviendrait « artériel » + « e »
            if suffix.hasPrefix("e"), let last = stem.last, stem.dropLast().last == last { return nil }
            return (stem, suffix)
        }
        // Pluriel / féminin d'un terme correct : rien à faire
        if stems.contains(where: { known.contains($0.stem) }) { return nil }
        // 1. Même squelette
        for (stem, suffix) in stems {
            if let entry = index[Self.skeleton(stem)] {
                guard let hit = entry else { return nil }   // ambigu
                return Self.matchCase(hit + suffix, like: word)
            }
        }
        // 2. Mots longs : une lettre de différence
        for (stem, suffix) in stems {
            if let hit = fuzzy(Self.skeleton(stem)) { return Self.matchCase(hit + suffix, like: word) }
        }
        return nil
    }

    private func fuzzy(_ k: String) -> String? {
        guard k.count >= Self.fuzzyMinLength - 1 else { return nil }
        var found: String?
        for candidate in longKeys where abs(candidate.count - k.count) <= 1 {
            // Une lettre ajoutée ou retirée à la fin, c'est une autre forme
            // du mot (artériel / artérielle), pas une faute
            guard !candidate.hasPrefix(k), !k.hasPrefix(candidate) else { continue }
            guard Self.withinOneEdit(candidate, k), let term = index[candidate] ?? nil else { continue }
            if found != nil && found != term { return nil }   // plusieurs candidats
            found = term
        }
        return found
    }

    /// Distance d'édition ≤ 1.
    static func withinOneEdit(_ a: String, _ b: String) -> Bool {
        let x = Array(a), y = Array(b)
        if x == y { return true }
        if abs(x.count - y.count) > 1 { return false }
        var i = 0, j = 0, edits = 0
        while i < x.count && j < y.count {
            if x[i] == y[j] { i += 1; j += 1; continue }
            edits += 1
            if edits > 1 { return false }
            if x.count > y.count { i += 1 } else if x.count < y.count { j += 1 } else { i += 1; j += 1 }
        }
        edits += (x.count - i) + (y.count - j)
        return edits <= 1
    }

    /// Reprend la casse du mot d'origine (majuscule initiale).
    static func matchCase(_ term: String, like word: String) -> String {
        guard let f = word.first, f.isUppercase, let t = term.first, t.isLowercase else { return term }
        return t.uppercased() + term.dropFirst()
    }
}
