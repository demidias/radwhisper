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
    private let rules: [(Rx, String)]
    /// Mots dont la casse ne doit pas être modifiée (acronymes, noms propres).
    public let protectedWords: Set<String>

    public static let empty = Lexicon(vocabulary: [], replacements: [:], regex: [])

    public init(vocabulary: [String], replacements: [String: String], regex: [RegexRule]) {
        self.vocabulary = vocabulary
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
            if let rx = Rx(validating: r.motif) { rules.append((rx, r.remplacement)) }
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

    public func apply(_ text: String) -> String {
        rules.reduce(text) { $1.0.replace($0, $1.1) }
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
