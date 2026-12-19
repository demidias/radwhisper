import Foundation

/// Lexique personnalisé (lexique.json).
///
/// - `vocabulaire` : termes passés à Whisper comme amorce ; ceux qui contiennent
///   une majuscule (IRM, BI-RADS, Doppler) voient aussi leur casse imposée.
/// - `remplacements` : « forme entendue » → « forme correcte », insensible à la
///   casse, mot entier, tirets / espaces interchangeables, plus longue d'abord.
/// - `regex` : remplacements avancés (syntaxe ICU, $1 pour les groupes).
public struct Lexicon: Sendable {
    public struct RegexRule: Codable, Sendable {
        public var motif: String
        public var remplacement: String
    }

    struct File: Codable {
        var vocabulaire: [String]?
        var remplacements: [String: String]?
        var regex: [RegexRule]?
    }

    public let vocabulary: [String]
    /// Termes de référence (vocabulaire + formes correctes des remplacements),
    /// sans doublon, pour l'IA externe.
    public let terms: [String]
    private let rules: [(Rx, String)]
    /// Mots dont la casse ne doit pas être modifiée (acronymes, noms propres).
    public let protectedWords: Set<String>
    /// Orthographe médicale (dictionnaire de radiologie, chargé par l'app)
    public var speller = MedicalSpeller.empty
    /// Correcteur d'homophones (et/est, a/à…) appris sur des comptes rendus bien écrits
    public var homophones = HomophoneCorrector.empty

    public static let empty = Lexicon(vocabulary: [], replacements: [:], regex: [])

    public init(vocabulary: [String], replacements: [String: String], regex: [RegexRule]) {
        self.vocabulary = vocabulary
        var seen = Set<String>()
        self.terms = (vocabulary + replacements.values.sorted()).filter {
            let k = $0.trimmingCharacters(in: .whitespaces).lowercased()
            return !k.isEmpty && seen.insert(k).inserted
        }
        var pairs: [(String, String)] = replacements.map { ($0.key, $0.value) }
        // Casse imposée pour les termes du vocabulaire qui contiennent une majuscule
        for term in vocabulary where term.contains(where: { $0.isUppercase }) {
            if replacements[term.lowercased()] == nil { pairs.append((term, term)) }
        }
        pairs.sort { $0.0.count > $1.0.count }

        var rules: [(Rx, String)] = []
        for (from, to) in pairs {
            let parts = from.split(whereSeparator: { $0 == " " || $0 == "-" }).map {
                NSRegularExpression.escapedPattern(for: String($0))
            }
            guard !parts.isEmpty else { continue }
            let pattern = "(?<![\\w])" + parts.joined(separator: "[\\s\\-]+") + "(?![\\w])"
            rules.append((Rx(pattern, caseInsensitive: true), NSRegularExpression.escapedTemplate(for: to)))
        }
        for r in regex {
            // Accepte aussi la syntaxe Python « \\1 » (ICU attend « $1 »)
            let template = Rx("\\\\(\\d)").replace(r.remplacement, "\\$$1")
            if let rx = Rx(validating: r.motif) { rules.append((rx, template)) }
        }
        self.rules = rules

        var protected = Set<String>()
        for w in vocabulary + Array(replacements.values) {
            for token in w.split(whereSeparator: { $0 == " " }) where token.contains(where: { $0.isUppercase }) {
                protected.insert(String(token))
            }
        }
        self.protectedWords = protected
    }

    public init(jsonData: Data) throws {
        let f = try JSONDecoder().decode(File.self, from: jsonData)
        self.init(vocabulary: f.vocabulaire ?? [], replacements: f.remplacements ?? [:], regex: f.regex ?? [])
    }

    /// Applique les règles. Sécurité : une règle qui ferait disparaître ou
    /// modifierait un nombre présent dans le texte est ignorée.
    public func apply(_ text: String) -> String {
        rules.reduce(text) { current, rule in
            let next = rule.0.replace(current, rule.1)
            return Self.keepsNumbers(from: current, in: next) ? next : current
        }
    }

    static let numberRx = Rx("\\d+(?:[.,]\\d+)?")

    static func keepsNumbers(from a: String, in b: String) -> Bool {
        func nums(_ s: String) -> [String: Int] {
            let ns = s as NSString
            var c: [String: Int] = [:]
            for m in numberRx.matches(s) { c[ns.substring(with: m.range).replacingOccurrences(of: ",", with: "."), default: 0] += 1 }
            return c
        }
        let na = nums(a), nb = nums(b)
        return na.allSatisfy { (nb[$0.key] ?? 0) >= $0.value }
    }

    /// Amorce pour Whisper : quelques termes du domaine, séparés par des virgules.
    public func whisperPrompt(maxCharacters: Int = 600) -> String? {
        guard !vocabulary.isEmpty else { return nil }
        var out = ""
        for term in vocabulary {
            let next = out.isEmpty ? term : out + ", " + term
            if next.count > maxCharacters { break }
            out = next
        }
        return out + "."
    }
}
