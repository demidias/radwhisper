import Foundation

/// Modèles de texte (« macros ») déclenchés par « insérer modèle … ».
///
/// Chaque modèle est un fichier `macros/<nom>.txt`. Une première ligne
/// facultative `# alias: a, b, c` déclare d'autres noms. Les champs à compléter
/// s'écrivent entre crochets : `[...]`, `[indication]`.
public struct MacroLibrary: Sendable {
    public struct Macro: Sendable, Equatable {
        public let name: String
        public let aliases: [String]
        public let body: String
    }

    public enum MatchResult: Equatable, Sendable {
        case macro(Macro)
        case notFound(query: String)
    }

    public private(set) var macros: [Macro]

    public init(macros: [Macro] = []) {
        self.macros = macros.sorted { $0.name < $1.name }
    }

    public static func parse(name: String, contents: String) -> Macro {
        var lines = contents.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var aliases: [String] = []
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            let l = first.trimmingCharacters(in: .whitespaces)
            if let r = l.range(of: "^#\\s*alias\\s*:", options: [.regularExpression, .caseInsensitive]) {
                aliases += l[r.upperBound...].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            lines.removeFirst()
        }
        var body = lines.joined(separator: "\n")
        while body.hasSuffix("\n") { body.removeLast() }
        return Macro(name: name, aliases: aliases, body: body)
    }

    public static func load(directory: URL) -> MacroLibrary {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else {
            return MacroLibrary()
        }
        let macros = files.filter { $0.pathExtension.lowercased() == "txt" }.compactMap { url -> Macro? in
            guard let s = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return parse(name: url.deletingPathExtension().lastPathComponent, contents: s)
        }
        return MacroLibrary(macros: macros)
    }

    // « insérer le modèle écho abdo normale », « modèle radio thorax », « macro courrier »
    static let triggerRx = Rx(
        "^(?:inser(?:er|e|ez)|insertion|mettre|mets|mettez)?\\s*(?:(?:le|la|du|un|une)\\s+)?"
            + "(?:modele|macro|trame|gabarit)\\s+(.+)$")

    /// Analyse une transcription brute. `nil` : ce n'est pas une commande de modèle.
    public func match(_ raw: String, threshold: Double = 0.72) -> MatchResult? {
        let norm = raw.normalizedForMatching
        guard let m = Self.triggerRx.firstMatch(norm) else { return nil }
        let query = m.group(1, in: norm as NSString)!
        var best: (Macro, Double)?
        for macro in macros {
            for candidate in [macro.name] + macro.aliases {
                let score = Self.score(query, candidate.normalizedForMatching)
                if score > (best?.1 ?? 0) { best = (macro, score) }
            }
        }
        if let (macro, score) = best, score >= threshold { return .macro(macro) }
        return .notFound(query: query)
    }

    /// Meilleur score entre comparaison globale et comparaison mot à mot.
    static func score(_ query: String, _ candidate: String) -> Double {
        max(similarity(query, candidate), wordSimilarity(query, candidate))
    }

    /// Mot à mot, tolérant aux abréviations (« abdo » = « abdominale ») et aux
    /// accords (« normal » = « normale »). Chaque mot du candidat est apparié au
    /// mot le plus proche de la requête ; les mots en trop pénalisent le score.
    static func wordSimilarity(_ query: String, _ candidate: String) -> Double {
        func stem(_ w: Substring) -> String {
            var s = String(w)
            for suffix in ["es", "s", "e"] where s.count > 4 && s.hasSuffix(suffix) {
                s.removeLast(suffix.count)
                break
            }
            return s
        }
        let q = query.split(separator: " ").map(stem)
        let c = candidate.split(separator: " ").map(stem)
        guard !q.isEmpty, !c.isEmpty else { return 0 }
        var total = 0.0
        for cw in c {
            var best = 0.0
            for qw in q {
                var sim = similarity(qw, cw)
                let (short, long) = qw.count <= cw.count ? (qw, cw) : (cw, qw)
                if short.count >= 3 && long.hasPrefix(short) { sim = max(sim, 0.95) }
                best = max(best, sim)
            }
            total += best
        }
        return total / Double(max(c.count, q.count))
    }

    /// Similarité 0…1 fondée sur la distance de Levenshtein (sur les caractères).
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        if x.isEmpty && y.isEmpty { return 1 }
        var prev = Array(0...y.count)
        var cur = [Int](repeating: 0, count: y.count + 1)
        for i in 1...max(x.count, 1) where !x.isEmpty {
            cur[0] = i
            for j in stride(from: 1, through: y.count, by: 1) {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x[i - 1] == y[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        let dist = x.isEmpty ? y.count : prev[y.count]
        return 1 - Double(dist) / Double(max(x.count, y.count))
    }
}

/// Recherche des champs `[...]` dans un texte (positions en UTF-16, comme l'API
/// d'accessibilité de macOS).
public enum TemplateFields {
    static let fieldRx = Rx("\\[[^\\]\\n]*\\]")

    public static func fields(in text: String) -> [NSRange] {
        fieldRx.matches(text).map(\.range)
    }

    /// Champ suivant / précédent par rapport à la sélection courante, avec
    /// retour au début (ou à la fin). `limitTo` restreint la recherche
    /// (ex. au modèle qui vient d'être inséré).
    public static func next(
        in text: String, selection: NSRange, forward: Bool, limitTo: NSRange? = nil
    ) -> NSRange? {
        var all = fields(in: text)
        if let lim = limitTo {
            all = all.filter { $0.location >= lim.location && NSMaxRange($0) <= NSMaxRange(lim) }
        }
        guard !all.isEmpty else { return nil }
        if forward {
            let from = NSMaxRange(selection)
            return all.first(where: { $0.location >= from && $0 != selection }) ?? all.first
        } else {
            let to = selection.location
            return all.last(where: { NSMaxRange($0) <= to && $0 != selection }) ?? all.last
        }
    }
}
