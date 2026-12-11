import Foundation

/// Niveau 1 — commandes vocales françaises.
///
/// Chaque commande reconnue (« virgule », « à la ligne »…) est remplacée par un
/// *jeton* (caractère de la zone Unicode privée) que ni le lexique ni la
/// typographie ne peuvent confondre avec du texte. La ponctuation que Whisper
/// a pu ajouter autour de la commande est absorbée : la commande explicite fait
/// foi. `render` transforme enfin les jetons en ponctuation.
public enum VoiceCommands {

    public enum Token: String, CaseIterable, Sendable {
        case paragraph = "\u{E000}", newline = "\u{E001}", comma = "\u{E002}", semicolon = "\u{E003}"
        case colon = "\u{E004}", period = "\u{E005}", question = "\u{E006}", exclamation = "\u{E007}"
        case ellipsis = "\u{E008}", openParen = "\u{E009}", closeParen = "\u{E00A}"
        case openQuote = "\u{E00B}", closeQuote = "\u{E00C}", dash = "\u{E00D}", slash = "\u{E00E}"

        var rendered: String {
            switch self {
            case .paragraph: return "\n\n"
            case .newline: return "\n"
            case .comma: return ","
            case .semicolon: return ";"
            case .colon: return ":"
            case .period: return "."
            case .question: return "?"
            case .exclamation: return "!"
            case .ellipsis: return "…"
            case .openParen: return "("
            case .closeParen: return ")"
            case .openQuote: return "«"
            case .closeQuote: return "»"
            case .dash: return "-"
            case .slash: return "/"
            }
        }

        var isPunctuation: Bool {
            [.comma, .semicolon, .colon, .period, .question, .exclamation, .ellipsis].contains(self)
        }
    }

    // Séparateurs souples : Whisper écrit « point-virgule », « point virgule », « Point, virgule »…
    private static let S = "[\\s\\-,]+"
    private static let A = "[’']\\s*"
    private static let OUVR = "ouvr(?:ez|ir|e|ons)"
    private static let FERM = "ferm(?:ez|er|e|ons)"

    /// Ordre important : expressions longues avant les courtes.
    /// `nil` = « point » seul, soumis à `pointIsCommand`.
    static let commands: [(Token?, String)] = [
        (.paragraph, "nouveau\(S)paragraphe|nouvel\(S)alin[ée]a|saut\(S)de\(S)paragraphe"),
        (.newline, "(?:retour\(S))?[àa]\(S)la\(S)ligne|nouvelle\(S)ligne|retour\(S)ligne"),
        (.semicolon, "point\(S)virgule"),
        (.question, "point\(S)d\(A)interrogation"),
        (.exclamation, "point\(S)d\(A)exclamation"),
        (.ellipsis, "points\(S)de\(S)suspension|trois\(S)petits\(S)points"),
        (.colon, "deux\(S)points"),
        (.period, "point\(S)final"),
        (.openParen, "\(OUVR)\(S)(?:la\(S))?parenth[èe]se|parenth[èe]se\(S)ouvrante"),
        (.closeParen, "\(FERM)\(S)(?:la\(S))?parenth[èe]se|parenth[èe]se\(S)fermante"),
        (.openQuote, "\(OUVR)\(S)(?:les\(S))?guillemets?"),
        (.closeQuote, "\(FERM)\(S)(?:les\(S))?guillemets?"),
        (.slash, "barre\(S)oblique"),
        (.dash, "tiret"),
        (.comma, "virgule"),
        (nil, "point"),
    ]

    /// Ponctuation collée par Whisper autour d'une commande (absorbée).
    private static let absorb = "[\\s,;:.!?…]*"

    static let commandRx: Rx = {
        let alts = commands.map { "(\($0.1))" }.joined(separator: "|")
        return Rx("\(absorb)(?<![\\w’'\\-])(?:\(alts))(?![\\w’'\\-])\(absorb)", caseInsensitive: true)
    }()

    /// « point » est un nom commun dans ces contextes.
    static let pointNounBefore: Set<String> = [
        "le", "un", "ce", "au", "du", "en", "chaque", "quel", "tel", "même", "premier", "second",
        "deuxième", "troisième", "dernier", "bon", "mauvais", "son", "mon", "ton", "notre", "votre",
        "leur", "cet", "point", "mis", "faire", "fait",
    ]
    static let pointNounAfter = Rx(
        "^\\s*(?:de\\b|d[’']|du\\b|des\\b|sur\\b|culminant|commun|fort|faible|noir|chaud|cl[ée]\\b|"
            + "mort\\b|critique|focal|douloureux|précis|important|essentiel|central|d['’]appui)",
        caseInsensitive: true)
    private static let wordRx = Rx("[\\w’']+")

    /// Indice de la commande (dans `commands`) qui a produit la correspondance.
    private static func commandIndex(_ m: NSTextCheckingResult) -> Int? {
        for i in 0..<commands.count where m.range(at: i + 1).location != NSNotFound {
            return i
        }
        return nil
    }

    static func pointIsCommand(_ m: NSTextCheckingResult, idx: Int, in ns: NSString) -> Bool {
        let r = m.range(at: idx + 1)
        let before = ns.substring(to: r.location)
        let tail = String(before.suffix(40))
        if let last = wordRx.matches(tail).last {
            let w = (tail as NSString).substring(with: last.range).lowercased()
            if pointNounBefore.contains(w) { return false }
        }
        let after = ns.substring(from: r.location + r.length)
        return !pointNounAfter.test(after)
    }

    /// Vrai si la dictée contient au moins une commande de *ponctuation*.
    public static func hasPunctuationCommand(_ text: String, pointAlone: Bool = true) -> Bool {
        let ns = text as NSString
        for m in commandRx.matches(text) {
            guard let i = commandIndex(m) else { continue }
            if let tok = commands[i].0 {
                if tok.isPunctuation { return true }
            } else if pointAlone && pointIsCommand(m, idx: i, in: ns) {
                return true
            }
        }
        return false
    }

    /// Whisper transcrit souvent « deux points » par « 2. » ou « 2 points ».
    /// Après un en-tête de compte rendu (« Indication 2. »), c'est un deux-points.
    static let headerColonRx = Rx(
        "(?<![\\w])(indications?|techniques?|r[ée]sultats?|conclusions?|comparaisons?|ant[ée]c[ée]dents|motif|"
            + "examen|objet|protocole|synth[èe]se|clinique|renseignements\\s+cliniques|histoire|contexte)"
            + "\\s*,?\\s+(?:2|deux)\\s*(?:\\.|points?\\b)",
        caseInsensitive: true)

    public static func fixHeaderColon(_ text: String) -> String {
        headerColonRx.replace(text, "$1 \(Token.colon.rawValue) ")
    }

    /// Remplace les commandes vocales par des jetons.
    public static func apply(_ text: String, pointAlone: Bool = true) -> String {
        commandRx.replace(text) { m, ns in
            guard let i = commandIndex(m) else { return ns.substring(with: m.range) }
            let tok: Token
            if let t = commands[i].0 {
                tok = t
            } else {
                guard pointAlone, pointIsCommand(m, idx: i, in: ns) else { return ns.substring(with: m.range) }
                tok = .period
            }
            return " \(tok.rawValue) "
        }
    }

    /// Remplace les jetons par la ponctuation finale.
    public static func render(_ text: String) -> String {
        var t = text
        for tok in Token.allCases where tok != .dash {
            t = t.replacingOccurrences(of: tok.rawValue, with: tok.rendered)
        }
        // Tiret : puce en début de ligne, tiret d'incise ailleurs
        let dash = Token.dash.rawValue
        let lines = t.components(separatedBy: "\n").map { line -> String in
            var l = line
            let stripped = l.drop(while: { $0 == " " })
            if stripped.hasPrefix(dash) {
                l = "- " + stripped.dropFirst().drop(while: { $0 == " " })
            }
            return l.replacingOccurrences(of: dash, with: " – ")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Nettoyage de la sortie Whisper

    static let hesitationRx = Rx(
        "(?<![\\w’'\\-])(?:euh+|heu+|hum+|hm+|mmh+|bah|ben\\s+euh)(?![\\w’'\\-])[\\s,]*",
        caseInsensitive: true)

    public static func removeHesitations(_ text: String) -> String {
        hesitationRx.replace(text, " ")
    }

    static let afterStopRx = Rx("([.!?…]+)(\\s+)([^\\W\\d_][\\w’'\\-]*)")
    static let whisperPunctRx = Rx("(?<!\\d)[,.]|[,.](?!\\d)|[;:!?…]")

    /// Supprime la ponctuation ajoutée par Whisper (hors décimales « 2,5 » / « 3.5 »)
    /// et remet en minuscule les majuscules qui suivaient une fin de phrase supprimée.
    public static func stripWhisperPunctuation(_ text: String, protected: Set<String> = []) -> String {
        let lowered = afterStopRx.replace(text) { m, ns in
            let word = m.group(3, in: ns)!
            if protected.contains(word) || !word.isPlainCapitalized { return ns.substring(with: m.range) }
            return m.group(1, in: ns)! + m.group(2, in: ns)! + word.lowercased()
        }
        return whisperPunctRx.replace(lowered, " ")
    }
}
