import Foundation

/// Petite surcouche à NSRegularExpression (moteur ICU : lookbehind, Unicode,
/// disponible sur macOS comme sous Linux pour les tests).
public struct Rx: @unchecked Sendable {
    public let re: NSRegularExpression

    public init(_ pattern: String, caseInsensitive: Bool = false) {
        var opts: NSRegularExpression.Options = []
        if caseInsensitive { opts.insert(.caseInsensitive) }
        do {
            re = try NSRegularExpression(pattern: pattern, options: opts)
        } catch {
            fatalError("Expression régulière invalide : \(pattern) — \(error)")
        }
    }

    public init?(validating pattern: String, caseInsensitive: Bool = false) {
        var opts: NSRegularExpression.Options = []
        if caseInsensitive { opts.insert(.caseInsensitive) }
        guard let r = try? NSRegularExpression(pattern: pattern, options: opts) else { return nil }
        re = r
    }

    public func matches(_ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length))
    }

    public func firstMatch(_ s: String) -> NSTextCheckingResult? {
        re.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length))
    }

    public func test(_ s: String) -> Bool { firstMatch(s) != nil }

    /// Remplacement avec gabarit ($1, $2…)
    public func replace(_ s: String, _ template: String) -> String {
        re.stringByReplacingMatches(
            in: s, range: NSRange(location: 0, length: (s as NSString).length),
            withTemplate: template)
    }

    /// Remplacement calculé : la fermeture reçoit le résultat et la chaîne source (NSString).
    public func replace(_ s: String, _ transform: (NSTextCheckingResult, NSString) -> String) -> String {
        let ns = s as NSString
        var out = ""
        var cursor = 0
        for m in matches(s) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            out += transform(m, ns)
            cursor = m.range.location + m.range.length
        }
        out += ns.substring(from: cursor)
        return out
    }
}

extension NSTextCheckingResult {
    /// Texte du groupe `i`, ou nil s'il n'a pas participé.
    public func group(_ i: Int, in ns: NSString) -> String? {
        let r = range(at: i)
        return r.location == NSNotFound ? nil : ns.substring(with: r)
    }
}

extension String {
    /// Minuscules, sans accents ni ponctuation, espaces normalisés — pour comparer.
    public var normalizedForMatching: String {
        let folded = self.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "fr_FR"))
        let cleaned = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(cleaned).split(separator: " ").joined(separator: " ")
    }

    /// « La » → vrai ; « IRM », « T2 », « la » → faux.
    var isPlainCapitalized: Bool {
        guard let f = first, f.isUppercase else { return false }
        let rest = dropFirst()
        return rest.isEmpty || rest.allSatisfy { $0.isLowercase || $0 == "-" || $0 == "'" || $0 == "’" }
    }
}
