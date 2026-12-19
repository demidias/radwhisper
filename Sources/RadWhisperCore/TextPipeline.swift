import Foundation

/// Post-traitement complet (niveau 1) d'une transcription Whisper.
///
///     brut → hallucinations → hésitations → ponctuation Whisper (auto)
///          → commandes vocales (jetons) → lexique → rendu → typographie → majuscules
///
/// Le niveau 2 (LLM) s'insère après `process` via `finalize`, et le contexte
/// du curseur est appliqué au tout dernier moment (`adaptToCursor`).
public struct TextPipeline: Sendable {
    public var lexicon: Lexicon

    public init(lexicon: Lexicon = .empty) {
        self.lexicon = lexicon
    }

    // Phrases que Whisper « entend » dans le silence ou le bruit (corpus de sous-titres)
    static let hallucinationRx = Rx(
        "[^.!?\\n]*(?:sous-titr|amara\\.org|merci d['’]avoir regardé|abonnez-vous|"
            + "radio-canada|n['’]oubliez pas de vous abonner)[^.!?\\n]*[.!?]*",
        caseInsensitive: true)
    static let soloHallucinations: Set<String> = ["merci", "merci beaucoup", "au revoir", "bonsoir", "bon appetit"]
    static let whitespaceRx = Rx("\\s+")

    public static func removeHallucinations(_ text: String) -> String {
        let t = hallucinationRx.replace(text, " ")
        if soloHallucinations.contains(t.normalizedForMatching) { return "" }
        return t
    }

    /// Niveau 1.
    public func process(_ raw: String, settings: EffectiveSettings) -> String {
        let p = settings.post
        var t = Self.whitespaceRx.replace(raw, " ").trimmingCharacters(in: .whitespaces)
        t = Self.removeHallucinations(t)
        if p.supprimerHesitations { t = VoiceCommands.removeHesitations(t) }
        if p.commandesVocales { t = VoiceCommands.fixHeaderColon(t) }

        let strip: Bool
        switch p.ponctuationWhisper {
        case "supprimer": strip = true
        case "garder": strip = false
        default: strip = p.commandesVocales && VoiceCommands.hasPunctuationCommand(t, pointAlone: p.pointSeul)
        }
        if strip { t = VoiceCommands.stripWhisperPunctuation(t, protected: lexicon.protectedWords) }
        if p.commandesVocales { t = VoiceCommands.apply(t, pointAlone: p.pointSeul) }
        t = lexicon.apply(t)
        if p.orthographeMedicale { t = lexicon.speller.correct(t) }
        if p.homophones { t = lexicon.homophones.correct(t) }
        t = VoiceCommands.render(t)
        return finalize(t, settings: settings)
    }

    /// Typographie et majuscules (appliqué aussi après le LLM).
    public func finalize(_ text: String, settings: EffectiveSettings) -> String {
        var t = Typography.fixSpacing(text, highSpace: settings.highSpace)
        if settings.post.majuscules { t = Typography.capitalizeSentences(t) }
        return t
    }

    /// Adapte le début du texte à ce qui précède le curseur.
    ///
    /// - Parameter before: texte juste avant le curseur ; `nil` si inconnu
    ///   (on suppose alors un début de phrase, sans espace).
    public func adaptToCursor(_ text: String, before: String?, settings: EffectiveSettings) -> String {
        guard var first = text.first else { return text }
        var t = text

        // Majuscule initiale
        if settings.post.majuscules, let b = before {
            let trimmed = b.trimmingCharacters(in: CharacterSet(charactersIn: " \t\u{00A0}\u{202F}"))
            let sentenceStart = trimmed.isEmpty || trimmed.hasSuffix("\n")
                || [".", "!", "?", ":", "•"].contains(where: { trimmed.hasSuffix($0) })
                || Self.endsWithBullet(trimmed)
            if !sentenceStart {
                t = lowercaseFirstWord(t)
            }
        }

        // Espace initiale
        if let b = before, let last = b.last {
            let noSpaceAfter: Set<Character> = ["(", "«", "'", "’", "/", "-", "\u{00A0}", "\u{202F}", "[", "“", "\""]
            if !last.isWhitespace && !noSpaceAfter.contains(last) {
                first = t.first!
                if first.isLetter || first.isNumber || "(«–[".contains(first) {
                    t = " " + t
                } else if ";:!?»".contains(first) {
                    t = settings.highSpace + t
                }
            }
        }
        return t
    }

    static func endsWithBullet(_ s: String) -> Bool {
        let lastLine = s.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        return ["-", "–", "•"].contains(lastLine.trimmingCharacters(in: .whitespaces))
    }

    private func lowercaseFirstWord(_ t: String) -> String {
        guard let r = t.range(of: "^[\\p{L}’'\\-]+", options: .regularExpression) else { return t }
        let word = String(t[r])
        guard word.isPlainCapitalized, !lexicon.protectedWords.contains(word) else { return t }
        return word.lowercased() + t[r.upperBound...]
    }
}
