import Foundation

/// Correcteur d'homophones (« le foie et de taille normale » → « est »).
///
/// Whisper confond des mots qui se prononcent pareil : et/est, a/à, ou/où,
/// son/sont, on/ont, ces/ses, ce/se, la/là, peu/peut, -é/-er. Le bon mot se
/// déduit de ses voisins : on compte, dans des comptes rendus bien écrits
/// (phrases fournies avec l'application et votre corpus), quels mots
/// entourent chaque forme, puis on garde la forme la plus plausible
///     P(forme | mot avant) × P(mot après | forme)
/// avec, en plus, la suite exacte des trois mots quand elle a été vue.
///
/// Prudent : on ne corrige que si le contexte est nettement en faveur de
/// l'autre forme et s'il a été observé plusieurs fois ; sinon le mot reste.
public struct HomophoneCorrector: Sendable {

    /// Mots qui se prononcent pareil (minuscules).
    public static let groups: [[String]] = [
        ["et", "est"], ["a", "à"], ["ou", "où"], ["son", "sont"], ["on", "ont"],
        ["ces", "ses"], ["ce", "se"], ["la", "là"], ["peu", "peut"],
    ]

    public static let empty = HomophoneCorrector(texts: [])

    private var unigrams: [String: Int] = [:]
    private var bigrams: [String: Int] = [:]
    private var trigrams: [String: Int] = [:]
    private static let alternatives: [String: [String]] = {
        var d: [String: [String]] = [:]
        for g in groups { for w in g { d[w] = g.filter { $0 != w } } }
        return d
    }()

    /// Écart minimal de score (ln) : l'autre forme doit être ≥ 4 fois plus plausible.
    public var minRatio = log(4.0)
    /// Observations minimales du contexte retenu.
    public var minEvidence = 2

    /// Mots observés dans les textes d'apprentissage.
    public var vocabularySize: Int { unigrams.count }

    public init(texts: [String]) {
        for t in texts { learn(t) }
    }

    /// Ajoute un texte bien écrit aux statistiques.
    public mutating func learn(_ text: String) {
        let toks = ["<s>"] + Self.tokenize(text).map(\.norm) + ["<s>"]
        for (i, w) in toks.enumerated() {
            unigrams[w, default: 0] += 1
            if i > 0 { bigrams[toks[i - 1] + "\u{1}" + w, default: 0] += 1 }
            if i > 1 { trigrams[toks[i - 2] + "\u{1}" + toks[i - 1] + "\u{1}" + w, default: 0] += 1 }
        }
    }

    // MARK: Correction

    public struct Change: Equatable, Sendable {
        public var from: String
        public var to: String
    }

    public func correct(_ text: String) -> String { correctWithChanges(text).text }

    public func correctWithChanges(_ text: String) -> (text: String, changes: [Change]) {
        guard !unigrams.isEmpty else { return (text, []) }
        let toks = Self.tokenize(text)
        guard !toks.isEmpty else { return (text, []) }
        var out = text as NSString
        var changes: [Change] = []
        // De la fin vers le début : les positions restent valables
        for i in toks.indices.reversed() {
            let t = toks[i]
            guard t.isWord else { continue }
            let left = i > 0 ? toks[i - 1].norm : "<s>"
            let right = i + 1 < toks.count ? toks[i + 1].norm : "<s>"
            let left2 = i > 1 ? toks[i - 2].norm : "<s>"
            let right2 = i + 2 < toks.count ? toks[i + 2].norm : "<s>"
            // Lettre ou sigle en capitales hors début de phrase (« hépatite A ») : intouchable
            let letters = t.text.filter(\.isLetter)
            if letters.allSatisfy(\.isUppercase) && (letters.count > 1 || left != "<s>") { continue }
            guard let best = choice(for: t.norm, left2: left2, left: left, right: right, right2: right2) else { continue }
            let replacement = Self.matchCase(best, like: t.text)
            out = out.replacingCharacters(in: t.range, with: replacement) as NSString
            changes.insert(Change(from: t.text, to: replacement), at: 0)
        }
        return (out as String, changes)
    }

    /// Petits mots peu parlants (« et le siège » / « est le siège ») : à côté
    /// d'eux, il faut avoir vu la suite de trois mots.
    static let functionWords: Set<String> = [
        "le", "la", "les", "l'", "un", "une", "des", "de", "d'", "du", "au", "aux", "en",
        "à", "a", "et", "est", ",", "<s>",
    ]

    private struct Context {
        var score: Double
        var evidence: Int
        var middle = 0.0, right = 0.0, left = 0.0   // trigrammes (avant, forme, après), (forme, +1, +2), (-2, -1, forme)
    }

    /// Forme à mettre à la place de `word` dans ce contexte, ou nil.
    public func choice(for word: String, left2: String = "<s>", left: String, right: String,
                       right2: String = "<s>") -> String? {
        let alts = alternatives(of: word)
        guard !alts.isEmpty else { return nil }
        func c(_ d: [String: Int], _ k: String) -> Double { Double(d[k] ?? 0) }
        func context(_ v: String) -> Context {
            let lv = c(bigrams, left + "\u{1}" + v), vr = c(bigrams, v + "\u{1}" + right)
            let lvr = c(trigrams, left + "\u{1}" + v + "\u{1}" + right)
            let vrr = c(trigrams, v + "\u{1}" + right + "\u{1}" + right2)
            let llv = c(trigrams, left2 + "\u{1}" + left + "\u{1}" + v)
            let score = log(lv + 0.3) + log(vr + 0.3) - log(c(unigrams, v) + 1)
                + log(lvr + 0.3) + log(vrr + 0.3) + log(llv + 0.3)
            return Context(score: score, evidence: Int(lv + vr + 2 * lvr + vrr + llv),
                           middle: lvr, right: vrr, left: llv)
        }
        let current = context(word)
        var best: (form: String, ctx: Context)?
        for v in alts {
            let s = context(v)
            if best == nil || s.score > best!.ctx.score { best = (v, s) }
        }
        guard let (form, ctx) = best else { return nil }
        if Self.functionWords.contains(right) && ctx.right == 0 && ctx.middle == 0 { return nil }
        if Self.functionWords.contains(left) && ctx.left == 0 && ctx.middle == 0 { return nil }
        guard ctx.evidence >= minEvidence,
              ctx.evidence > 2 * current.evidence,
              ctx.score - current.score >= minRatio else { return nil }
        return form
    }

    /// Autres formes possibles : groupe d'homophones, ou -é ↔ -er quand
    /// l'autre forme a été vue (« dilaté » / « dilater », « à contrôler »).
    func alternatives(of w: String) -> [String] {
        if let g = Self.alternatives[w] { return g }
        guard w.count >= 4 else { return [] }
        var alt: String?
        if w.hasSuffix("é") { alt = String(w.dropLast()) + "er" }
        else if w.hasSuffix("er") { alt = String(w.dropLast(2)) + "é" }
        guard let a = alt, (unigrams[a] ?? 0) >= 2 else { return [] }
        return [a]
    }

    // MARK: Découpage

    struct Token {
        var range: NSRange
        var text: String
        /// Forme comparée : minuscules, « <n> » pour un nombre, « <s> » pour
        /// une fin de phrase ou de ligne, « , » pour une virgule
        var norm: String
        var isWord: Bool
    }

    /// Mot élidé (l', d', qu'), mot (avec traits d'union), nombre, ponctuation.
    private static let tokenRx = Rx("\\p{L}+['’](?=\\p{L})|[\\p{L}\\p{N}]+(?:-[\\p{L}\\p{N}]+)*|[.!?;:\\n,\u{E000}-\u{F8FF}]")

    static func tokenize(_ text: String) -> [Token] {
        let ns = text as NSString
        return tokenRx.matches(text).map { m in
            let s = ns.substring(with: m.range)
            if s == "," || s == "\u{E002}" { return Token(range: m.range, text: s, norm: ",", isWord: false) }
            if s.count == 1, let ch = s.unicodeScalars.first, !CharacterSet.alphanumerics.contains(ch) {
                return Token(range: m.range, text: s, norm: "<s>", isWord: false)
            }
            if s.first?.isNumber == true {
                return Token(range: m.range, text: s, norm: "<n>", isWord: false)
            }
            let norm = s.lowercased().replacingOccurrences(of: "’", with: "'")
            return Token(range: m.range, text: s, norm: norm, isWord: !norm.hasSuffix("'"))
        }
    }

    static func matchCase(_ term: String, like word: String) -> String {
        guard let f = word.first, f.isUppercase, let t = term.first, t.isLowercase else { return term }
        return t.uppercased() + term.dropFirst()
    }

    /// Phrases de référence : une par ligne, lignes vides et « # » ignorées.
    public static func parse(_ text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }
}
