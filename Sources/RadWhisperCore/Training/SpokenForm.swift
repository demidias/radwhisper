import Foundation

/// Forme « dite » d'un texte écrit : ce que Whisper doit apprendre à produire.
///
/// Si vous dictez la ponctuation (habitude Dragon), le modèle doit apprendre à
/// écrire littéralement « virgule », « à la ligne »… que le post-traitement
/// convertit ensuite. Ainsi le texte cible correspond exactement à ce que
/// vous prononcez, et `TextPipeline.process(SpokenForm.make(t))` ≈ `t`.
public enum SpokenForm {

    public static func make(_ written: String, dictatePunctuation: Bool) -> String {
        let text = written.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
        guard dictatePunctuation else {
            // Lecture naturelle : la ponctuation est laissée à Whisper ; les
            // retours à la ligne et puces ne se prononcent pas.
            let flat = Rx("(?m)^\\s*[-–•]\\s+").replace(text, "")
            return Rx("\\s+").replace(flat, " ").trimmingCharacters(in: .whitespaces)
        }

        var t = text
        // Paragraphes et lignes
        t = Rx("\\n[ \\t]*\\n+").replace(t, " \u{E000} ")
        t = Rx("\\n").replace(t, " \u{E001} ")
        // Puces en début de ligne (après un saut ou au début)
        t = Rx("(^|\u{E000} |\u{E001} )\\s*[-–•]\\s+").replace(t, "$1 tiret ")
        // Tiret d'incise
        t = Rx("\\s[–—]\\s").replace(t, " tiret ")
        t = Rx("\\s-\\s").replace(t, " tiret ")
        // Ponctuation (les décimales 2,5 / 3.5 et les heures 10:30 sont conservées)
        let rules: [(String, String)] = [
            ("\\.{3}|…", " points de suspension "),
            ("\\?", " point d'interrogation "),
            ("!", " point d'exclamation "),
            (";", " point-virgule "),
            ("(?<!\\d):|:(?!\\d)", " deux-points "),
            ("(?<!\\d),|,(?!\\d)", " virgule "),
            ("(?<!\\d)\\.|\\.(?!\\d)", " point "),
            ("\\(", " ouvrez la parenthèse "),
            ("\\)", " fermez la parenthèse "),
            ("«\\s*", " ouvrez les guillemets "),
            ("\\s*»", " fermez les guillemets "),
            ("(?<=\\p{L})\\s*/\\s*(?=\\p{L})", " barre oblique "),
        ]
        for (pattern, spoken) in rules { t = Rx(pattern).replace(t, spoken) }
        t = t.replacingOccurrences(of: "\u{E000}", with: " nouveau paragraphe ")
            .replacingOccurrences(of: "\u{E001}", with: " à la ligne ")
        return Rx("\\s+").replace(t, " ").trimmingCharacters(in: .whitespaces)
    }
}

/// Découpe un compte rendu en passages à lire (≤ ~20 s chacun, limite de
/// Whisper : 30 s). Les retours à la ligne sont gardés dans les passages pour
/// que le modèle apprenne aussi « à la ligne ».
public enum ReadingSegmenter {
    public static func segments(_ text: String, maxCharacters: Int = 180) -> [String] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        // Unités : phrases, chacune suivie de son séparateur d'origine
        var units: [(String, String)] = []
        for (li, line) in normalized.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if li > 0, !units.isEmpty { units[units.count - 1].1 += "\n" }
            guard !trimmed.isEmpty else { continue }
            let sentences = Rx("(?<=[.!?…])\\s+(?=\\S)").replace(trimmed, "\u{E0FF}")
                .components(separatedBy: "\u{E0FF}")
            for s in sentences where !s.isEmpty { units.append((s, " ")) }
        }
        var out: [String] = []
        var current = ""
        for (u, sep) in units {
            if !current.isEmpty && current.count + u.count > maxCharacters {
                out.append(current.trimmingCharacters(in: .whitespacesAndNewlines))
                current = ""
            }
            current += u + (sep.contains("\n") ? String(repeating: "\n", count: min(2, sep.filter { $0 == "\n" }.count)) : " ")
        }
        let last = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { out.append(last) }
        return out
    }
}
